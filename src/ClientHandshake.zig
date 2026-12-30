//! TLS 1.3 client handshake state machine.
//!
//! Owns the running transcript hash and drives the handshake message sequence.
//! Does no I/O: the caller feeds in decrypted record bytes and receives bytes
//! to send. RFC 8446 §4, Appendix A.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;
const builtin = @import("builtin");

const backend = @import("crypto");
const Sha256 = backend.sha2.Sha256;
const Sha384 = backend.sha2.Sha384;
const stdx = @import("stdx");
const buffer = stdx.buffer;

const aead = @import("aead.zig");
const alert = @import("alert.zig");
const alpn = @import("alpn.zig");
const AlpnProtocols = alpn.Protocols;
const capabilities = @import("capabilities.zig");
const certificate = @import("certificate.zig");
const certificate_chain = @import("certificate_chain.zig");
const Certificate = @import("certificate_parser.zig");
const certificate_request = @import("certificate_request.zig");
const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const client_hello = @import("client_hello.zig");
const ec_kex = @import("ec_kex.zig");
const p256 = ec_kex.p256;
const p384 = ec_kex.p384;
const encrypted_extensions = @import("encrypted_extensions.zig");
const errors = @import("errors.zig");
const EstablishedClientSession = @import("EstablishedClientSession.zig");
const extension_type = @import("extension_type.zig");
const OfferedExtensions = extension_type.OfferedExtensions;
const finished = @import("finished.zig");
const frame = @import("frame.zig");
const fuzz_compat = @import("fuzz_compat.zig");
const handshake = @import("handshake.zig");
/// Max consecutive KeyUpdates with no intervening application data before we
/// treat the peer as flooding us. RFC 8446 §4.6.3 allows either side to force
/// updates, so the stream must be bounded. Reset by application data.
const max_post_handshake_key_updates = handshake.max_post_handshake_key_updates;
/// RFC 8446 §4.6.1 permits servers to send multiple NewSessionTickets. Keep a
/// separate, generous burst bound so tickets cannot consume the KeyUpdate cap.
const max_post_handshake_new_session_tickets =
    handshake.max_post_handshake_new_session_tickets;
const handshake_core = @import("handshake_core.zig");
const handshake_key_pairs = @import("handshake_key_pairs.zig");
const hkdf = @import("hkdf.zig");
const PskKind = hkdf.PskKind;
const NamedGroup = @import("kex.zig").NamedGroup;
const level = @import("level.zig");
const memx = @import("memx.zig");
const PendingWrite = @import("pending_write.zig").PendingWrite;
const Random = @import("random.zig").Random;
const RecordLayer = @import("RecordLayer.zig");
const server_hello = @import("server_hello.zig");
const signature = @import("signature.zig");
const SignatureScheme = @import("signature_scheme.zig").SignatureScheme;
const suite_state = @import("suite_state.zig");
const HashArm = suite_state.HashArm;
const traffic_secrets = @import("traffic_secrets.zig");
const transcript_util = @import("transcript.zig");
const wiremod = @import("wire.zig");
const x25519 = @import("x25519.zig");

pub const CertificateChain = certificate_chain.CertificateChain;
/// One caller-owned resumption ticket, shared with
/// `EstablishedClientSession.deriveSessionTicket`. RFC 8446 §4.6.1, §4.2.11.
pub const SessionTicket = EstablishedClientSession.SessionTicket;
pub const max_out_len = frame.max_wire_record_len;
pub const OutBuffer = frame.OutBuffer;
pub const KeyUpdateRequest = handshake.KeyUpdateRequest;
/// Named so a caller can spell the type its `Event.new_session_ticket` arm
/// carries. RFC 8446 §4.6.1. Defined with the event shapes in handshake.zig,
/// because both roles' event types name it.
pub const NewSessionTicket = handshake.NewSessionTicket;
pub const HandshakeReader = handshake.Reader;
pub const HandshakeType = handshake.Type;
pub const Signer = signature.Signer;

/// Maximum retained peer-chain certificates: leaf plus intermediates.
pub const max_peer_chain_len = 8;
pub const PeerChain = buffer.Array([]const u8, max_peer_chain_len);

const ClientHandshake = @This();

/// Server P-256 share backing `serverShareForTest` in approved-only builds,
/// where X25519 is not advertised. Module-scoped so the borrowed share pointer
/// outlives the helper call.
var test_p256_server_keypair: p256.KeyPair = undefined;

/// The ServerHello share for the group the first flight carried: X25519 by
/// default, P-256 in an approved-only build.
fn serverShareForTest(server_kp: *const x25519.KeyPair) server_hello.KeyShare {
    if (comptime capabilities.supportsGroup(.client, .x25519))
        return .{ .x25519 = &server_kp.public_key.data };
    test_p256_server_keypair =
        p256.KeyPair.generateDeterministic(.init(@splat(0x5c))) catch unreachable;
    return .{ .secp256r1 = &test_p256_server_keypair.public_key.data };
}

/// A hand-built ClientHello whose first flight carries a group this build
/// advertises: X25519 by default, P-256 in an approved-only build, which does
/// not advertise X25519.
fn encodeClientHelloForTest(buf: []u8, key: x25519.PublicKey) ![]u8 {
    return client_hello.encode(buf, try clientHelloParamsForTest(key));
}

/// Params for `encodeClientHelloForTest`.
fn clientHelloParamsForTest(key: x25519.PublicKey) !client_hello.EncodeParams {
    if (comptime capabilities.supportsGroup(.client, .x25519))
        return .{ .random = .zero, .public_key = key };
    const seed: [32]u8 = @splat(0x5a);
    const p256_key = try p256.KeyPair.generateDeterministic(.init(seed));
    return .{
        .random = .zero,
        .public_key = key,
        .public_key_p256 = p256_key.public_key,
    };
}

/// These tests rewrite an X25519 first flight or hand-build the default
/// transcript, which an approved-only build does not produce. Their subject is
/// the default profile, so they do not apply there.
fn skipOutsideDefaultFirstFlight() error{SkipZigTest}!void {
    if (!capabilities.supportsGroup(.client, .x25519)) return error.SkipZigTest;
}

test "traffic secrets: retained only when requested" {
    var store: traffic_secrets.TrafficSecrets = .init();
    defer store.secureZero();

    var config = try testConfig(rfc8448_client_keypair);
    config.insecure_no_chain_anchor = true;

    var plain: ClientHandshake = .init(config);
    defer plain.deinit();
    try testing.expectError(error.NotRetained, plain.trafficSecrets());

    config.traffic_secrets = &store;
    var hs: ClientHandshake = .init(config);
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    const kept = try hs.trafficSecrets();
    try testing.expect(kept.client_handshake != null);
    try testing.expect(kept.server_handshake != null);
    try testing.expect(kept.client_application == null);
    try testing.expectEqual(@as(u8, 32), kept.len);
    try testing.expectEqual(@as(usize, 32), kept.client_handshake.?.bytes().len);
    // RFC 8448 §3 — server_handshake_traffic_secret for this trace.
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0xb6, 0x7b, 0x7d, 0x69, 0x0c, 0xc1, 0x6c, 0x4e,
            0x75, 0xe5, 0x42, 0x13, 0xcb, 0x2d, 0x37, 0xb4,
            0xe9, 0xc9, 0x12, 0xbc, 0xde, 0xd9, 0x10, 0x5d,
            0x42, 0xbe, 0xfd, 0x59, 0xd3, 0x91, 0xad, 0x38,
        },
        kept.server_handshake.?.bytes(),
    );

    // The engine never wipes lent memory: the caller owns teardown of the store.
    const client_bytes = kept.client_handshake.?.bytes();
    hs.deinit();
    try testing.expect(store.client_handshake != null);
    try testing.expectEqualSlices(u8, client_bytes, store.client_handshake.?.bytes());
}

test "start validates hybrid policy before key generation and output" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{
            .supported_groups = &.{.x25519_mlkem768},
            .initial_key_share = .secp256r1_mlkem768,
        },
    });
    defer client.deinit();

    var out: [max_out_len]u8 = @splat(0xaa);
    try testing.expectError(error.InvalidHybridPolicy, client.start(&out));
    try testing.expectEqual(ClientHandshake.State.start, client.state());
    try testing.expect(mem.allEqual(u8, &out, 0xaa));
}

// RFC 8446 §4.2.8 — the default client sends a post-quantum key share without
// any caller configuration.
test "start: the default policy sends an X25519MLKEM768 share" {
    if (comptime !capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;

    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();

    var out: [max_out_len]u8 = undefined;
    const record = try client.start(&out);
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    try testing.expectEqual(@as(usize, 1), parsed.hybrid_key_shares.len);
    try testing.expectEqual(.x25519_mlkem768, parsed.hybrid_key_shares.get(0).group);
}

// A caller that pins one cipher suite, one advertised group, and one share
// gets exactly that first flight; the capability table is the default, not a
// floor.
test "start: cipher_suites, advertised_groups, and key_share_groups pin the first flight" {
    if (comptime !capabilities.supportsGroup(.client, .x25519))
        return error.SkipZigTest;
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
        .cipher_suites = &.{.aes_128_gcm_sha256},
        .advertised_groups = &.{.x25519},
        .key_share_groups = &.{.x25519},
    });
    defer client.deinit();

    var out: [max_out_len]u8 = undefined;
    const record = try client.start(&out);
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    try testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x13, 0x01 },
        parsed.cipher_suites,
    );
    try testing.expect(parsed.groups.contains(.x25519));
    try testing.expect(!parsed.groups.contains(.secp256r1));
    try testing.expect(!parsed.groups.contains(.x25519_mlkem768));
    try testing.expect(parsed.public_key != null);
    try testing.expect(parsed.public_key_p256 == null);
    try testing.expect(parsed.public_key_p384 == null);
    try testing.expectEqual(@as(usize, 0), parsed.hybrid_key_shares.len);
}

// The hybrid lane pins its offer and its share the same way: one group, one
// share, no classical entries.
test "start: advertised_groups and key_share_groups pin the hybrid share alone" {
    if (comptime !capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .recommended,
        .advertised_groups = &.{.x25519_mlkem768},
        .key_share_groups = &.{.x25519_mlkem768},
    });
    defer client.deinit();

    var out: [max_out_len]u8 = undefined;
    const record = try client.start(&out);
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    try testing.expect(parsed.groups.contains(.x25519_mlkem768));
    try testing.expect(!parsed.groups.contains(.x25519));
    try testing.expect(!parsed.groups.contains(.secp256r1));
    try testing.expectEqual(@as(usize, 1), parsed.hybrid_key_shares.len);
    try testing.expectEqual(.x25519_mlkem768, parsed.hybrid_key_shares.get(0).group);
    try testing.expect(parsed.public_key == null);
    try testing.expect(parsed.public_key_p256 == null);
    try testing.expect(parsed.public_key_p384 == null);
}

// advertised_groups alone decides both what is offered and which default
// shares follow: the advertised list is the source, not a filter on a fixed
// share set.
test "start: advertised_groups alone sets the offer and its shares" {
    if (comptime !capabilities.supportsGroup(.client, .secp256r1))
        return error.SkipZigTest;
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
        .advertised_groups = &.{.secp256r1},
    });
    defer client.deinit();

    var out: [max_out_len]u8 = undefined;
    const record = try client.start(&out);
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    try testing.expect(parsed.groups.contains(.secp256r1));
    try testing.expect(!parsed.groups.contains(.x25519));
    try testing.expect(parsed.public_key == null);
    try testing.expect(parsed.public_key_p256 != null);
}

// key_share_groups trims only the shares; the default advertised set is
// unchanged, so the flight still advertises groups it did not key.
test "start: key_share_groups trims the shares, not the offer" {
    if (comptime !capabilities.supportsGroup(.client, .x25519))
        return error.SkipZigTest;
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
        .key_share_groups = &.{.x25519},
    });
    defer client.deinit();

    var out: [max_out_len]u8 = undefined;
    const record = try client.start(&out);
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    try testing.expect(parsed.groups.contains(.x25519));
    try testing.expect(parsed.groups.contains(.secp256r1));
    try testing.expect(parsed.public_key != null);
    try testing.expect(parsed.public_key_p256 == null);
}

// An advertised hybrid group with no share is the HRR case: the server can
// ask for it, and the retry path keys it then.
test "start: advertised hybrid without a share is offered but unkeyed" {
    if (comptime !capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .recommended,
        .advertised_groups = &.{ .x25519, .x25519_mlkem768 },
        .key_share_groups = &.{.x25519},
    });
    defer client.deinit();

    var out: [max_out_len]u8 = undefined;
    const record = try client.start(&out);
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    try testing.expect(parsed.groups.contains(.x25519));
    try testing.expect(parsed.groups.contains(.x25519_mlkem768));
    try testing.expectEqual(@as(usize, 0), parsed.hybrid_key_shares.len);
    try testing.expect(parsed.public_key != null);
}

test "validate: the cipher and group pins refuse unusable values" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    const base: Config = .{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
    };

    var empty_suites = base;
    empty_suites.cipher_suites = &.{};
    try testing.expectError(error.EmptyCipherSuites, empty_suites.validate());

    var empty_groups = base;
    empty_groups.key_share_groups = &.{};
    try testing.expectError(error.EmptyKeyShareGroups, empty_groups.validate());

    var empty_advertised = base;
    empty_advertised.advertised_groups = &.{};
    try testing.expectError(error.EmptyAdvertisedGroups, empty_advertised.validate());

    var missing_p384 = base;
    missing_p384.key_share_groups = &.{.secp384r1};
    try testing.expectError(error.MissingP384KeyPair, missing_p384.validate());

    var advertised_missing_p384 = base;
    advertised_missing_p384.advertised_groups = &.{.secp384r1};
    try testing.expectError(error.MissingP384KeyPair, advertised_missing_p384.validate());

    if (capabilities.supportsGroup(.client, .x25519)) {
        var share_not_advertised = base;
        share_not_advertised.advertised_groups = &.{.x25519};
        share_not_advertised.key_share_groups = &.{.secp256r1};
        try testing.expectError(error.InvalidHybridPolicy, share_not_advertised.validate());
    }

    var advertised_hybrid_without_policy = base;
    advertised_hybrid_without_policy.advertised_groups = &.{.x25519_mlkem768};
    if (capabilities.supportsGroup(.client, .x25519_mlkem768)) {
        try testing.expectError(
            error.InvalidHybridPolicy,
            advertised_hybrid_without_policy.validate(),
        );
    } else {
        try testing.expectError(
            error.HybridGroupUnavailable,
            advertised_hybrid_without_policy.validate(),
        );
    }

    var unkeyed_hybrid = base;
    unkeyed_hybrid.key_share_groups = &.{.x25519_mlkem768};
    if (capabilities.supportsGroup(.client, .x25519_mlkem768)) {
        try testing.expectError(error.InvalidHybridPolicy, unkeyed_hybrid.validate());
    } else {
        try testing.expectError(error.HybridGroupUnavailable, unkeyed_hybrid.validate());
    }

    if (!capabilities.supportsCipherSuite(.chacha20_poly1305_sha256)) {
        var unoffered_suite = base;
        unoffered_suite.cipher_suites = &.{.chacha20_poly1305_sha256};
        try testing.expectError(error.UnsupportedCipherSuite, unoffered_suite.validate());
    }
}

// RFC 8446 §4.2.8 — every KeyShareEntry carries the sender's real public
// key. A deferred server-side key is all zero, so init refuses it (#136).
test "init refuses deferred X25519 or P-256 keypairs" {
    var deferred = [_]KeyPairs{
        try .init(try .generate()),
        .initDeferredP256(try .generate(), .init(@splat(0x42))),
        .initDeferred(.init(@splat(0x11)), .init(@splat(0x42))),
        .initDeferredWithP384(.init(@splat(0x11)), .init(@splat(0x42)), .init(@splat(0x43))),
    };
    // No constructor defers X25519 alone; the check must not depend on one.
    deferred[0].derived.remove(.x25519);
    for (&deferred) |*kp| {
        defer kp.secureZero();
        try testing.expectError(error.DeferredKeyPair, requireDerivedKeyPairs(kp));
    }
    var eager: KeyPairs = try .init(try .generate());
    defer eager.secureZero();
    try requireDerivedKeyPairs(&eager);
}

const Core = handshake_core.Client;
const Suite = suite_state.Suite;
const CoreError = handshake_core.Error;
const Level = level.Level;
const HandshakeBuffer = buffer.Slice(u8);

/// Caller-owned client certificate chain and signer for client authentication.
pub const ClientCredentials = handshake_core.Credentials;

/// Comfortable default for handshake-message reassembly across records.
pub const recommended_handshake_storage = 4 * frame.max_plaintext_len;
pub const Storage = buffer.Array(u8, recommended_handshake_storage);
/// Caller-owned storage for the verified leaf public key between Certificate
/// and CertificateVerify. Certificated handshakes require at least this many
/// bytes in `Config.leaf_key_storage` or `StorageBinding.leaf_key_storage`.
pub const leaf_key_storage_len = handshake_core.leaf_key_storage_len;
pub const KeyPairs = handshake_key_pairs.KeyPairs;
pub const HybridPolicyError = capabilities.HybridPolicyError;
pub const HybridPolicy = capabilities.HybridPolicy;
pub const KemPolicyError = capabilities.KemPolicyError;

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Config = struct {
    pub const ValidationError = HybridPolicyError || KemPolicyError ||
        error{
            MissingP384KeyPair,
            RecordSizeLimitTooSmall,
            RecordSizeLimitTooLarge,
            EmptyCipherSuites,
            UnsupportedCipherSuite,
            EmptyAdvertisedGroups,
            EmptyKeyShareGroups,
        };

    /// Fresh ephemeral shares for ClientHello and any hybrid retry.
    keypairs: KeyPairs,
    /// One source for SNI and the certificate reference identity.
    host_name: ?[]const u8,
    /// Unix time used for certificate validity checks.
    now_sec: i64,
    /// ClientHello random supplied by the caller.
    random: Random,
    bundle: ?*const crypto.Certificate.Bundle = null,
    insecure_no_chain_anchor: bool = false,
    /// Server certificate identity mode. `.leaf_fingerprint` needs no CA
    /// bundle and leaves fingerprint authorization to the application.
    certificate_identity: certificate.IdentityPolicy = .certificate_authority,
    /// Caller-owned ALPN names, retained through a possible retry and for
    /// `selectedAlpnProtocol()`: the selected protocol is a slice of this
    /// list, not a copy.
    alpn_protocols: AlpnProtocols = &.{},
    /// RFC 8449 §4 — offer the largest TLSInnerPlaintext this client can receive.
    record_size_limit: ?u16 = null,
    /// RFC 10024 hybrid key exchange. `.recommended` advertises and shares
    /// X25519MLKEM768, or `.empty` for a classical first flight.
    hybrid: HybridPolicy = .recommended,
    /// draft-ietf-tls-mlkem §4 standalone groups, in offer order. Empty by
    /// default; each listed group is shared unless `key_share_groups` omits it.
    kem_groups: []const NamedGroup = &.{},
    /// Cipher suites offered in ClientHello, in order. Null offers the build's
    /// capability table; an override must be non-empty and name only suites
    /// this build implements.
    cipher_suites: ?[]const CipherSuite = null,
    /// Replaces supported_groups, in order. Null advertises the hybrid
    /// policy's groups and every present keypair. Every `key_share_groups`
    /// entry must appear here; a hybrid group without a share is advertised
    /// only, so a HelloRetryRequest can ask for it.
    advertised_groups: ?[]const NamedGroup = null,
    /// Replaces the first flight's key_share entries, in order. Null shares
    /// one entry per advertised group the keypairs can answer. A share group
    /// must appear in the advertised set. A `secp384r1` share, alone or as the
    /// classical half of `secp384r1_mlkem1024`, needs `keypairs.p384`;
    /// `validate` fails with `error.MissingP384KeyPair` without it. A client
    /// that pins this list without pinning `advertised_groups` still
    /// advertises every group the keypairs can answer.
    key_share_groups: ?[]const NamedGroup = null,
    /// Caller-owned storage for handshake messages spanning records. Extraction
    /// clears the session's post-handshake buffer; bind persistent storage with
    /// `EstablishedClientSession.bindPostHandshakeStorage` if the connection
    /// must reassemble fragmented post-handshake messages after the handshake
    /// engine is released.
    reassembly: ?[]u8 = null,
    /// Caller-owned storage for the verified leaf public key between
    /// Certificate and CertificateVerify (`leaf_key_storage_len` bytes).
    /// Required when the server authenticates with a certificate; a PSK-only
    /// handshake needs none.
    leaf_key_storage: ?[]u8 = null,
    /// Optional retention of the verified peer chain, leaf first.
    peer_cert_buffer: ?[]u8 = null,
    /// Chain and signer used only when the server requests client authentication.
    credentials: ?ClientCredentials = null,
    extra_extensions: []const extension_type.ExtraExtension = &.{},
    required_extensions: []const u16 = &.{},
    peer_extensions: ?*encrypted_extensions.ExtensionSink = null,
    traffic_secrets: ?*traffic_secrets.TrafficSecrets = null,

    /// Whether this configuration offers `group`: the override when present,
    /// otherwise the default advertised set.
    fn advertises(self: *const Config, group: NamedGroup) bool {
        if (self.advertised_groups) |groups| {
            return mem.findScalar(NamedGroup, groups, group) != null;
        }
        if (mem.findScalar(NamedGroup, self.hybrid.supported_groups, group) != null)
            return true;
        if (mem.findScalar(NamedGroup, self.kem_groups, group) != null) return true;
        return switch (group) {
            .x25519 => capabilities.supportsGroup(.client, .x25519),
            .secp256r1 => true,
            .secp384r1 => self.keypairs.p384 != null,
            else => false,
        };
    }

    pub fn validate(self: *const Config) ValidationError!void {
        if (self.record_size_limit) |limit| {
            if (limit < 64) return error.RecordSizeLimitTooSmall;
            if (limit > frame.max_plaintext_len + 1) return error.RecordSizeLimitTooLarge;
        }
        try validateHybridPolicy(self.hybrid, &self.keypairs);
        try capabilities.validateKemGroups(.client, self.kem_groups);
        if (self.cipher_suites) |suites| {
            if (suites.len == 0) return error.EmptyCipherSuites;
            for (suites) |suite| {
                if (!capabilities.supportsCipherSuite(suite))
                    return error.UnsupportedCipherSuite;
            }
        }
        if (self.advertised_groups) |groups| {
            if (groups.len == 0) return error.EmptyAdvertisedGroups;
            for (groups, 0..) |group, index| {
                if (mem.findScalar(NamedGroup, groups[0..index], group) != null)
                    return error.InvalidHybridPolicy;
                switch (group) {
                    .x25519 => if (!capabilities.supportsGroup(.client, .x25519))
                        return error.HybridGroupUnavailable,
                    .secp256r1 => {},
                    .secp384r1 => if (self.keypairs.p384 == null)
                        return error.MissingP384KeyPair,
                    .mlkem768, .mlkem1024 => {
                        if (!capabilities.supportsKemGroup(.client, group))
                            return error.KemGroupUnavailable;
                        if (mem.findScalar(NamedGroup, self.kem_groups, group) == null)
                            return error.InvalidKemPolicy;
                    },
                    .x25519_mlkem768, .secp256r1_mlkem768, .secp384r1_mlkem1024 => {
                        if (!capabilities.supportsGroup(.client, group))
                            return error.HybridGroupUnavailable;
                        if (mem.findScalar(NamedGroup, self.hybrid.supported_groups, group) == null)
                            return error.InvalidHybridPolicy;
                    },
                    else => return error.InvalidHybridPolicy,
                }
            }
        }
        if (self.key_share_groups) |groups| {
            if (groups.len == 0) return error.EmptyKeyShareGroups;
            var hybrid_count: usize = 0;
            for (groups, 0..) |group, index| {
                if (mem.findScalar(NamedGroup, groups[0..index], group) != null)
                    return error.InvalidHybridPolicy;
                switch (group) {
                    .x25519 => if (!capabilities.supportsGroup(.client, .x25519))
                        return error.HybridGroupUnavailable,
                    .secp256r1 => {},
                    .secp384r1 => if (self.keypairs.p384 == null)
                        return error.MissingP384KeyPair,
                    .mlkem768, .mlkem1024 => {
                        if (!capabilities.supportsKemGroup(.client, group))
                            return error.KemGroupUnavailable;
                        if (mem.findScalar(NamedGroup, self.kem_groups, group) == null)
                            return error.InvalidKemPolicy;
                    },
                    .x25519_mlkem768, .secp256r1_mlkem768, .secp384r1_mlkem1024 => {
                        if (!capabilities.supportsGroup(.client, group))
                            return error.HybridGroupUnavailable;
                        hybrid_count += 1;
                        if (hybrid_count > 1) return error.InvalidHybridPolicy;
                        if (self.hybrid.initial_key_share != group)
                            return error.InvalidHybridPolicy;
                    },
                    else => return error.InvalidHybridPolicy,
                }
                if (!self.advertises(group)) return error.InvalidHybridPolicy;
            }
        }
    }
};

pub const ConfigError = Config.ValidationError;

/// A resumption ticket or an externally provisioned PSK. The tag replaces the
/// former early-data boolean and makes the two binder labels unambiguous.
pub const PskStart = union(enum) {
    // ast-grep-ignore: public-struct-field-default -- early data is an opt-in resumption option.
    pub const Resumption = struct {
        /// Borrowed until the handshake reaches `.connected` or fails: the
        /// engine retains slices into `ticket` for ServerHello and HRR retries.
        ticket: *const SessionTicket,
        /// Elapsed milliseconds since this ticket was received (RFC 8446 §4.2.11.1).
        age_ms: u32,
        /// Early data remains opt-in even when the ticket permits it.
        early_data: client_hello.EarlyDataOffer = .none,
    };
    /// Resumption from a zero-copy `SessionTicket.View` decoded from compact
    /// ticket bytes, avoiding the 1,096-byte `SessionTicket` struct. The
    /// buffer backing `ticket` must stay alive until the handshake reaches
    /// `.connected` or fails: the engine retains slices into it for ServerHello
    /// and HRR retries.
    // ast-grep-ignore: public-struct-field-default -- early data is an opt-in resumption option.
    pub const ResumptionView = struct {
        ticket: SessionTicket.View,
        /// Elapsed milliseconds since this ticket was received (RFC 8446 §4.2.11.1).
        age_ms: u32,
        /// Early data remains opt-in even when the ticket permits it.
        early_data: client_hello.EarlyDataOffer = .none,
    };
    pub const External = struct {
        identity: []const u8,
        /// RFC 9257 §6 requires at least 128 bits.
        psk: []const u8,
        /// The suite provisions the binder hash.
        cipher_suite: CipherSuite,
    };

    resumption: Resumption,
    resumption_view: ResumptionView,
    external: External,
};

/// Buffers whose addresses are stable only after an enclosing wrapper is pinned.
pub const StorageBinding = struct {
    reassembly: ?[]u8 = null,
    leaf_key_storage: ?[]u8 = null,
    peer_certificate: ?[]u8 = null,
};

/// Record-adapter view of the core's phase-tagged client state.
pub const State = enum {
    start,
    wait_sh,
    wait_ee,
    wait_cert_or_cr,
    wait_cert,
    wait_cv,
    wait_finished,
    send_finished,
    connected,
    extracted,
};

const Lifecycle = enum {
    active,
    extracted,
};

core: Core,
random: Random,
rx: RecordLayer.Rx,
tx: RecordLayer.Tx,
early_tx: ?RecordLayer.Tx,
pending_write: PendingWrite,
handshake_buf: HandshakeBuffer,
/// Consumed prefix of `handshake_buf` when a returned post-handshake ticket
/// still borrows the buffer; compacted on the next receive.
handshake_skip: usize,
peer_certificate: HandshakeBuffer,
peer_chain: PeerChain,
peer_extensions: ?*encrypted_extensions.ExtensionSink,
key_update_obligation: handshake.KeyUpdateObligation,
lifecycle: Lifecycle,

fn requireDerivedKeyPairs(keypairs: *const KeyPairs) error{DeferredKeyPair}!void {
    if (!keypairs.allPublicKeysDerived()) return error.DeferredKeyPair;
}

pub fn init(config: Config) ClientHandshake {
    requireDerivedKeyPairs(&config.keypairs) catch
        @panic("ClientHandshake.init: deferred keypair (server-only constructor)");
    var policy: certificate.Policy = .init;
    policy.bundle = config.bundle;
    policy.insecure_no_chain_anchor = config.insecure_no_chain_anchor;
    policy.identity = config.certificate_identity;
    policy.now_sec = config.now_sec;
    policy.host_name = config.host_name;
    var core: Core = .init(&.{}, policy);
    core.keypairs = config.keypairs;
    core.alpn = config.alpn_protocols;
    core.record_size_limit = config.record_size_limit;
    core.hybrid = config.hybrid;
    core.kem_groups = config.kem_groups;
    if (config.cipher_suites) |suites| core.cipher_suites = suites;
    core.advertised_groups = config.advertised_groups;
    core.key_share_groups = config.key_share_groups;
    core.credentials = config.credentials;
    core.allowed_extensions = config.extra_extensions;
    core.required_extensions = config.required_extensions;
    core.traffic_secret_storage = config.traffic_secrets;
    if (config.leaf_key_storage) |buf| core.useLeafKeyStorage(buf);
    if (config.peer_extensions) |sink| core.extension_sink = sink.*;
    return .{
        .core = core,
        .random = config.random,
        .rx = undefined,
        .tx = undefined,
        .early_tx = null,
        .pending_write = .idle,
        .handshake_buf = if (config.reassembly) |buf| .init(buf) else .empty,
        .handshake_skip = 0,
        .peer_certificate = if (config.peer_cert_buffer) |buf| .init(buf) else .empty,
        .peer_chain = .empty,
        .peer_extensions = config.peer_extensions,
        .key_update_obligation = .none,
        .lifecycle = .active,
    };
}

fn validateHybridPolicy(policy: HybridPolicy, keypairs: *const KeyPairs) ConfigError!void {
    try policy.validate();
    if (policy.requiresP384() and keypairs.p384 == null)
        return error.MissingP384KeyPair;
}

/// Bind storage only after a self-referential wrapper reaches its final address.
pub fn bindStorage(self: *ClientHandshake, storage: StorageBinding) void {
    assert(self.lifecycle == .active);
    if (storage.reassembly) |buf| {
        assert(self.handshake_buf.len == 0);
        self.handshake_buf = .init(buf);
    }
    if (storage.leaf_key_storage) |buf| {
        assert(self.state() == .start);
        self.core.useLeafKeyStorage(buf);
    }
    if (storage.peer_certificate) |buf| {
        assert(self.state() == .start);
        assert(self.peer_certificate.buffer.len == 0);
        self.peer_certificate = .init(buf);
    }
}

pub fn deinit(self: *ClientHandshake) void {
    switch (self.lifecycle) {
        .active => {
            switch (self.state()) {
                .start, .wait_sh => {},
                .extracted => unreachable,
                else => {
                    self.rx.deinit();
                    self.tx.deinit();
                },
            }
            if (self.early_tx) |*early| early.deinit();
        },
        .extracted => {},
    }
    self.core.deinit();
    self.* = undefined;
}

pub fn completeWrite(self: *ClientHandshake) void {
    assert(self.lifecycle == .active);
    self.pending_write.clear();
}

pub fn state(self: *const ClientHandshake) State {
    if (self.lifecycle == .extracted) return .extracted;
    return switch (self.core.state()) {
        .start => .start,
        .wait_server_hello, .wait_client_hello2 => .wait_sh,
        .wait_encrypted_extensions => .wait_ee,
        .wait_certificate => if (self.core.phase.wait_certificate.certificate_request == null)
            .wait_cert_or_cr
        else
            .wait_cert,
        .wait_certificate_verify => .wait_cv,
        .wait_finished => .wait_finished,
        .server_finished_verified => .send_finished,
        .connected => .connected,
    };
}

pub fn isConnected(self: *const ClientHandshake) bool {
    return self.lifecycle == .active and self.core.isConnected();
}

/// True when the completed handshake resumed via a session ticket PSK
/// (false for full certificate handshakes and external PSK handshakes).
pub fn isResumed(self: *const ClientHandshake) bool {
    assert(self.isConnected());
    return self.core.isResumed();
}

pub fn hasPendingWrite(self: *const ClientHandshake) bool {
    return self.pending_write.isPending();
}

pub fn hasPendingKeyUpdateResponse(self: *const ClientHandshake) bool {
    return self.key_update_obligation == .response_owed;
}

pub fn lastPeerAlert(self: *const ClientHandshake) ?alert.Alert {
    return self.core.lastAlert();
}

pub fn trafficSecrets(
    self: *const ClientHandshake,
) error{NotRetained}!*const traffic_secrets.TrafficSecrets {
    return self.core.trafficSecrets();
}

pub fn missingExtension(self: *const ClientHandshake) u16 {
    return self.core.missingExtension();
}

/// RFC 8446 §7.5 — derive regular exported keying material after connection.
pub fn exportKeyingMaterial(
    self: *const ClientHandshake,
    label: []const u8,
    context: ?[]const u8,
    out: []u8,
) hkdf.ExportError!void {
    if (!self.isConnected()) return error.NotConnected;
    return self.core.exportKeyingMaterial(label, context, out);
}

pub fn peerCertificateChain(self: *const ClientHandshake) []const []const u8 {
    if (!self.isConnected()) return &.{};
    return self.peer_chain.constSlice();
}

/// The authenticated server leaf DER in caller-owned chain storage. Null
/// before connection, after PSK authentication, and when retention is disabled.
pub fn peerLeafDer(self: *const ClientHandshake) ?[]const u8 {
    const chain = self.peerCertificateChain();
    return if (chain.len == 0) null else chain[0];
}

/// SHA-256 of the authenticated server leaf DER. Null before connection and
/// after PSK authentication. The application authorizes this identity.
pub fn peerCertificateFingerprint(self: *const ClientHandshake) ?certificate.Fingerprint {
    return self.core.peerCertificateFingerprint();
}

pub fn selectedAlpnProtocol(self: *const ClientHandshake) ?[]const u8 {
    return self.core.selectedAlpn();
}

pub fn cipherSuite(self: *const ClientHandshake) CipherSuite {
    assert(self.state() != .start);
    assert(self.state() != .wait_sh);
    assert(self.state() != .extracted);
    return self.core.selectedSuite().?;
}

/// The key-exchange group the handshake settled on, or null before the
/// ServerHello is accepted. Compare against `capabilities.hybrid_groups` and
/// `capabilities.kem_groups` to refuse a classical connection: a server may
/// select X25519 even when this client offered post-quantum groups.
pub fn negotiatedGroup(self: *const ClientHandshake) ?NamedGroup {
    return self.core.negotiatedGroup();
}

/// Move the connected state into the compact `EstablishedClientSession`.
/// Consumes the handshake engine: the moved-from record layers are wiped
/// (not freed), the ephemeral keypairs, early and handshake secrets, and
/// resumption master are erased, and `deinit` afterwards releases nothing
/// the session owns. Requires a connected session with no record awaiting a
/// write and no owed KeyUpdate response.
pub fn extractEstablished(self: *ClientHandshake) EstablishedClientSession {
    assert(self.isConnected());
    assert(!self.hasPendingWrite());
    assert(!self.hasPendingKeyUpdateResponse());
    assert(self.early_tx == null);
    const group = self.core.negotiatedGroup().?;
    const connected = self.core.phase.connected;
    var app_secrets = self.core.suite.clientAppSecrets();
    defer app_secrets.secureZero();
    var established: EstablishedClientSession = .init(
        self.rx,
        self.tx,
        app_secrets,
        group,
        connected.psk_kind,
        connected.key_update_count,
        connected.new_session_ticket_count,
    );
    established.last_peer_alert = self.core.lastAlert();
    // Extraction must not keep a pointer into worker scratch: a direct core
    // caller reuses the handshake engine after extraction. Callers that want
    // post-handshake reassembly bind their own persistent buffer explicitly.
    established.post_handshake_buf = .empty;
    established.post_handshake_skip = 0;
    // The compact session owns copies of the application secrets. Everything
    // else secret is wiped here: the ephemeral keypairs (already consumed at
    // ServerHello but possibly still retained by a direct core caller), the
    // early traffic secret, the handshake transcript and handshake secrets,
    // and the resumption master. The husk also drops the caller's
    // trust-bundle borrow, so the consumed engine retains no live key
    // material and `deinit` releases nothing the session owns.
    self.core.policy.bundle = null;
    self.core.wipeEphemeralKeypairs();
    self.core.wipeEarlySecret();
    self.core.early_offered = false;
    self.core.suite.secureZero();
    self.rx.secureZeroMovedFrom();
    self.tx.secureZeroMovedFrom();
    self.lifecycle = .extracted;
    return established;
}

pub const StartError = CoreError || ConfigError || error{TicketServerNameMismatch};
pub const ServerHelloError = CoreError;
pub const HelloRetryRequestError = CoreError;
pub const FlightError = CoreError;

fn sniName(self: *const ClientHandshake) ?[]const u8 {
    const host_name = self.core.policy.host_name orelse return null;
    if (Certificate.Parsed.isAddressLiteral(host_name)) return null;
    return host_name;
}

fn discardCoreOutputs(self: *ClientHandshake) void {
    while (self.core.next()) |_| {}
    self.core.queue = .init(&.{});
}

fn frameClientHello(self: *ClientHandshake, out: []u8, msg: []const u8) StartError![]const u8 {
    if (msg.len > frame.max_plaintext_len) return error.ClientHelloTooLarge;
    const header: frame.Header = .init(.handshake, @intCast(msg.len));
    header.write(out[0..frame.header_len]);
    self.discardCoreOutputs();
    self.pending_write.mark();
    return out[0 .. frame.header_len + msg.len];
}

pub fn start(self: *ClientHandshake, out: []u8) StartError![]const u8 {
    assert(self.state() == .start);
    if (out.len < frame.header_len) return error.BufferTooShort;
    try validateHybridPolicy(self.core.hybrid, &self.core.keypairs.?);
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var slots: [8]level.Output = undefined;
    staged.core.queue = .init(&slots);
    errdefer {
        staged.core.queue = .init(&.{});
        staged.core.deinit();
    }
    const msg = try staged.core.startEncoded(
        out[frame.header_len..],
        staged.random,
        staged.core.keypairs.?,
        staged.sniName(),
        staged.core.alpn,
        staged.core.allowed_extensions,
    );
    const record = try staged.frameClientHello(out, msg);
    self.* = staged;
    return record;
}

pub fn startWithPsk(
    self: *ClientHandshake,
    out: []u8,
    offer: PskStart,
) StartError![]const u8 {
    assert(self.state() == .start);
    assert(self.early_tx == null);
    if (out.len < frame.header_len) return error.BufferTooShort;
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var slots: [8]level.Output = undefined;
    staged.core.queue = .init(&slots);
    errdefer {
        staged.core.queue = .init(&.{});
        if (staged.early_tx) |*early| early.deinit();
        staged.core.deinit();
    }
    const msg = switch (offer) {
        .resumption => |resumption| try staged.startResumption(
            out,
            resumption.ticket.view(),
            resumption.age_ms,
            resumption.early_data,
        ),
        .resumption_view => |resumption| try staged.startResumption(
            out,
            resumption.ticket,
            resumption.age_ms,
            resumption.early_data,
        ),
        .external => |external| try staged.core.startEncodedWithExternalPsk(
            out[frame.header_len..],
            staged.random,
            staged.core.keypairs.?,
            staged.sniName(),
            staged.core.alpn,
            external.psk,
            external.identity,
            external.cipher_suite,
        ),
    };
    const record = try staged.frameClientHello(out, msg);
    self.* = staged;
    return record;
}

fn startResumption(
    self: *ClientHandshake,
    out: []u8,
    ticket: SessionTicket.View,
    age_ms: u32,
    early_data_offer: client_hello.EarlyDataOffer,
) StartError![]const u8 {
    // RFC 8446 §4.6.1 binds a ticket to the server identity, not only to the
    // SNI value: address-literals carry no SNI but still identify a server.
    if (!ticket.matchesServerName(self.core.policy.host_name))
        return error.TicketServerNameMismatch;
    const early_data: client_hello.EarlyDataOffer = if (ticket.max_early_data_size == null)
        .none
    else
        early_data_offer;
    self.core.psk_suite = ticket.cipher_suite;
    self.core.psk_alpn = ticket.alpn_protocol;
    // RFC 8446 §4.2.11.1: obfuscated_ticket_age = (age_ms + ticket_age_add) mod 2^32.
    const obfuscated_age = age_ms +% ticket.ticket_age_add;
    const msg = if (early_data == .offer)
        try self.core.startEncodedWithPskEarlyData(
            out[frame.header_len..],
            self.random,
            self.core.keypairs.?,
            self.sniName(),
            self.core.alpn,
            ticket.psk,
            ticket.identity,
            obfuscated_age,
        )
    else
        try self.core.startEncodedWithPsk(
            out[frame.header_len..],
            self.random,
            self.core.keypairs.?,
            self.sniName(),
            self.core.alpn,
            ticket.psk,
            ticket.identity,
            obfuscated_age,
        );
    if (early_data == .offer) {
        try self.core.offerEarlyData(ticket.psk);
        const secret = self.core.earlySecret().?;
        self.early_tx = try makeTxRecordLayerLimited(
            ticket.cipher_suite,
            secret,
            default_inner_limit,
        );
    }
    return msg;
}

/// Internal fixed-transcript seam; production callers use start/startWithPsk.
fn injectClientHello(self: *ClientHandshake, msg: []const u8) void {
    assert(self.state() == .start);
    var slots: [8]level.Output = undefined;
    self.core.queue = .init(&slots);
    self.core.start(msg) catch unreachable;
    self.discardCoreOutputs();
}

const RecordLayers = struct { rx: RecordLayer.Rx, tx: RecordLayer.Tx };
const default_inner_limit: u16 = frame.max_plaintext_len + 1;

fn makeTxRecordLayerLimited(
    suite: CipherSuite,
    bytes: []const u8,
    inner_limit: u16,
) aead.Error!RecordLayer.Tx {
    assert(inner_limit >= 64);
    assert(inner_limit <= default_inner_limit);
    switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
            const H = hkdf.HkdfSha256;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeTxRecordLayer(suite, secret);
            layer.inner_limit = inner_limit;
            return layer;
        },
        .aes_256_gcm_sha384 => {
            const H = hkdf.HkdfSha384;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeTxRecordLayer(suite, secret);
            layer.inner_limit = inner_limit;
            return layer;
        },
    }
}

fn makeRxRecordLayerLimited(
    suite: CipherSuite,
    bytes: []const u8,
    inner_limit: u16,
) aead.Error!RecordLayer.Rx {
    assert(inner_limit >= 64);
    assert(inner_limit <= default_inner_limit);
    switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
            const H = hkdf.HkdfSha256;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeRxRecordLayer(suite, secret);
            layer.inner_limit = inner_limit;
            return layer;
        },
        .aes_256_gcm_sha384 => {
            const H = hkdf.HkdfSha384;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeRxRecordLayer(suite, secret);
            layer.inner_limit = inner_limit;
            return layer;
        },
    }
}

fn makeRecordLayers(
    suite: CipherSuite,
    secrets: *const handshake_core.HandshakeSecrets,
    rx_limit: u16,
    tx_limit: u16,
) aead.Error!RecordLayers {
    var tx = try makeTxRecordLayerLimited(suite, secrets.client[0..secrets.len], tx_limit);
    errdefer tx.deinit();
    const rx = try makeRxRecordLayerLimited(suite, secrets.server[0..secrets.len], rx_limit);
    return .{ .rx = rx, .tx = tx };
}

pub fn processServerHello(self: *ClientHandshake, msg: []const u8) ServerHelloError!void {
    assert(self.state() == .wait_sh);
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: RetiredLayers = .{};
    errdefer retired.secureZeroMovedFrom();
    try staged.processServerHelloInPlace(msg, &retired);
    retired.deinit();
    self.* = staged;
}

/// Accept ServerHello on an already-staged engine. The caller owns rollback:
/// `handleHandshakeRecord` staged once, and public `processServerHello` stages
/// once around this call.
fn processServerHelloInPlace(
    self: *ClientHandshake,
    msg: []const u8,
    retired: *RetiredLayers,
) ServerHelloError!void {
    assert(self.state() == .wait_sh);
    var slots: [8]level.Output = undefined;
    self.core.queue = .init(&slots);
    try self.core.provideRetiringKemKeys(.plaintext, msg, &retired.kem);
    var secrets = self.core.handshakeSecrets().?;
    defer secrets.secureZero();
    const layers = try makeRecordLayers(
        self.core.selectedSuite().?,
        &secrets,
        default_inner_limit,
        default_inner_limit,
    );
    self.rx = layers.rx;
    self.tx = layers.tx;
    self.discardCoreOutputs();
}

/// Accept HelloRetryRequest on an already-staged engine and emit ClientHello2.
/// The caller owns rollback and retirement: `handleHandshakeRecord` staged
/// once, and public `processHelloRetryRequest` stages once around this call.
fn processHelloRetryRequestInPlace(
    self: *ClientHandshake,
    msg: []const u8,
    out: []u8,
    retired: *RetiredLayers,
) HelloRetryRequestError!?[]const u8 {
    assert(self.state() == .wait_sh);
    if (msg.len < 6 + 32) return null;
    if (!mem.eql(u8, msg[6..][0..32], &server_hello.hello_retry_request_random))
        return null;
    if (out.len < frame.header_len) return error.BufferTooShort;

    try self.validateHrrOffer(msg);
    var slots: [8]level.Output = undefined;
    self.core.queue = .init(&slots);
    const group = try self.core.acceptHelloRetryRequest(.plaintext, msg);
    const available = out.len - frame.header_len;
    const limited = out[frame.header_len..][0..@min(available, frame.max_plaintext_len)];
    const encoded = self.core.sendClientHello2RetiringKemKeys(
        group,
        self.random,
        self.core.keypairs.?,
        limited,
        &retired.kem,
    ) catch |err| switch (err) {
        error.BufferTooShort => if (available > frame.max_plaintext_len)
            return error.ClientHelloTooLarge
        else
            return error.BufferTooShort,
        else => return err,
    };
    const header: frame.Header = .init(.handshake, @intCast(encoded.len));
    header.write(out[0..frame.header_len]);
    self.discardCoreOutputs();
    assert(retired.early == null);
    retired.early = self.early_tx;
    self.secureZeroEarlyTxMovedFrom();
    return out[0 .. frame.header_len + encoded.len];
}

pub fn processHelloRetryRequest(
    self: *ClientHandshake,
    msg: []const u8,
    out: []u8,
) HelloRetryRequestError!?[]const u8 {
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: RetiredLayers = .{};
    errdefer retired.secureZeroMovedFrom();
    const result = try staged.processHelloRetryRequestInPlace(msg, out, &retired);
    retired.deinit();
    self.* = staged;
    return result;
}

const RetiredLayers = struct {
    rx: ?RecordLayer.Rx = null,
    tx: ?RecordLayer.Tx = null,
    early: ?RecordLayer.Tx = null,
    kem: handshake_core.KemKeys = .empty,

    fn deinit(self: *RetiredLayers) void {
        if (self.rx) |*layer| layer.deinit();
        if (self.tx) |*layer| layer.deinit();
        if (self.early) |*layer| layer.deinit();
        self.kem.deinit();
        self.* = undefined;
    }

    fn secureZeroMovedFrom(self: *RetiredLayers) void {
        if (self.rx) |*layer| layer.secureZeroMovedFrom();
        if (self.tx) |*layer| layer.secureZeroMovedFrom();
        if (self.early) |*layer| layer.secureZeroMovedFrom();
        // On rollback the outer staged copy still owns the same backend
        // handles; zero this transaction's copy without freeing them.
        crypto.secureZero(u8, mem.asBytes(&self.kem));
    }
};

fn secureZeroEarlyTxMovedFrom(self: *ClientHandshake) void {
    if (self.early_tx) |*early| early.secureZeroMovedFrom();
    self.early_tx = null;
}

pub const Event = handshake.Event;
pub const ReceiveEvent = handshake.ReceiveEvent;
pub const KeyUpdateEvent = handshake.KeyUpdateEvent;
pub const HandleError = ProcessError || ReceiveError || SendError || error{PendingWrite};
pub const AlertError = handshake.AlertError;

pub fn handleRecord(self: *ClientHandshake, record: []u8, out: []u8) HandleError!Event {
    assert(self.lifecycle == .active);
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.isConnected()) return handshake.clientHandleConnected(self, record, out);
    return self.handleHandshakeRecord(record, out);
}

noinline fn handleHandshakeRecord(
    self: *ClientHandshake,
    record: []u8,
    out: []u8,
) HandleError!Event {
    @branchHint(.cold);
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: RetiredLayers = .{};
    const ev = staged.handleHandshakeTransactional(record, out, &retired) catch |err| {
        retired.secureZeroMovedFrom();
        if (retired.rx != null) staged.rx.deinit();
        if (retired.tx != null) staged.tx.deinit();
        if (err == error.PeerAlert) self.core.last_alert = staged.core.last_alert;
        if (err == error.MissingRequiredExtension)
            self.core.missing_extension = staged.core.missing_extension;
        return err;
    };
    retired.deinit();
    self.* = staged;
    return ev;
}

fn handleHandshakeTransactional(
    self: *ClientHandshake,
    record: []u8,
    out: []u8,
    retired: *RetiredLayers,
) HandleError!Event {
    const ev: Event = if (try self.processHandshakeRecord(record, out, retired)) |bytes|
        .{ .write = bytes }
    else
        .none;
    if (ev == .write) self.pending_write.mark();
    return ev;
}

pub fn sendAlert(
    self: *ClientHandshake,
    description: alert.Description,
    out: []u8,
) AlertError![]const u8 {
    if (self.pending_write.isPending()) return error.PendingWrite;
    var msg: [2]u8 = undefined;
    const alert_level: alert.Level = if (description == .close_notify) .warning else .fatal;
    _ = alert.encode(&msg, alert_level, description) catch unreachable;
    const record = switch (self.state()) {
        .start, .wait_sh => alert.plaintextRecord(&msg, out),
        .extracted => unreachable,
        else => try self.tx.encrypt(.alert, &msg, out),
    };
    self.pending_write.mark();
    return record;
}

pub const SendError = RecordLayer.EncryptError || error{
    PendingWrite,
    PendingKeyUpdateResponse,
    UnexpectedMessage,
};

/// RFC 8449 §4 — largest application fragment the current TX epoch accepts.
pub fn maxOutboundPlaintext(self: *const ClientHandshake) usize {
    assert(self.isConnected());
    return @min(frame.max_plaintext_len, @as(usize, self.tx.inner_limit) - 1);
}

/// RFC 8446 §5.5 — true when the next application-data record would reach the
/// suite's AEAD usage limit. Send KeyUpdate(update_not_requested) first; the
/// limit blocks application data only, so KeyUpdate and alerts stay sendable.
pub fn txKeyUpdateDue(self: *const ClientHandshake) bool {
    assert(self.isConnected());
    return self.tx.keyUpdateDue();
}

/// RFC 8449 §4 — largest application fragment the current RX epoch accepts.
pub fn maxInboundPlaintext(self: *const ClientHandshake) usize {
    assert(self.isConnected());
    return @min(frame.max_plaintext_len, @as(usize, self.rx.inner_limit) - 1);
}

pub fn sendApplicationData(
    self: *ClientHandshake,
    plaintext: []const u8,
    out: []u8,
) SendError![]const u8 {
    assert(self.isConnected());
    return handshake.sendApplicationData(self, plaintext, out);
}

pub fn sendPreparedApplicationData(
    self: *ClientHandshake,
    plaintext_len: usize,
    out: []u8,
) SendError![]const u8 {
    assert(self.isConnected());
    return handshake.sendPreparedApplicationData(self, plaintext_len, out);
}

pub fn sendEarlyData(
    self: *ClientHandshake,
    plaintext: []const u8,
    out: []u8,
) SendError![]const u8 {
    if (self.early_tx == null) return error.BufferTooShort;
    if (self.pending_write.isPending()) return error.PendingWrite;
    const record = try self.early_tx.?.encrypt(.application_data, plaintext, out);
    self.pending_write.mark();
    return record;
}

pub fn txKtlsInfo(self: *const ClientHandshake) RecordLayer.KtlsInfo {
    assert(self.isConnected());
    var key = self.core.suite.clientAppKey();
    defer key.secureZero();
    return RecordLayer.ktlsInfoFromKey(&key, self.tx.iv, self.tx.seq);
}

pub fn rxKtlsInfo(self: *const ClientHandshake) RecordLayer.KtlsInfo {
    assert(self.isConnected());
    var key = self.core.suite.serverAppKey();
    defer key.secureZero();
    return RecordLayer.ktlsInfoFromKey(&key, self.rx.iv, self.rx.seq);
}

pub fn deriveSessionTicket(
    self: *const ClientHandshake,
    nst: NewSessionTicket,
) error{ NoResumptionSecret, TicketIdentityTooLong }!SessionTicket {
    assert(self.isConnected());
    if (nst.ticket.len > SessionTicket.max_identity_len) return error.TicketIdentityTooLong;
    const suite = self.core.selectedSuite().?;
    var psk: [48]u8 = undefined;
    defer crypto.secureZero(u8, &psk);
    self.core.resumptionPsk(nst.ticket_nonce, &psk) catch return error.NoResumptionSecret;
    const len: u8 = if (suite == .aes_256_gcm_sha384) 48 else 32;
    return SessionTicket.derive(
        suite,
        nst,
        psk[0..len],
        self.core.policy.host_name,
        self.selectedAlpnProtocol(),
    );
}

pub const ProcessError = frame.ParseError || RecordLayer.DecryptError || CoreError ||
    SendError || ClientFinishedError || alert.ParseError ||
    error{ IncompleteRecord, UnexpectedRecord, UnexpectedMessage, PeerAlert };

fn processHandshakeRecord(
    self: *ClientHandshake,
    record: []u8,
    out: []u8,
    retired: *RetiredLayers,
) ProcessError!?[]const u8 {
    const hdr = try frame.parseHeader(record);
    if (record.len < frame.header_len + hdr.length()) return error.IncompleteRecord;
    switch (hdr.content_type) {
        .change_cipher_spec => {
            if (self.state() == .start or self.state() == .send_finished)
                return error.UnexpectedRecord;
            try handshake.validateChangeCipherSpec(record[frame.header_len..][0..hdr.length()]);
            return null;
        },
        .handshake => {
            if (self.state() != .wait_sh) return error.UnexpectedRecord;
            if (hdr.length() == 0) return error.UnexpectedRecord;
            const msg = record[frame.header_len..][0..hdr.length()];
            if (try self.processHelloRetryRequestInPlace(msg, out, retired)) |ch2| return ch2;
            try self.processServerHelloInPlace(msg, retired);
            return null;
        },
        .application_data => {
            if (self.state() == .start or self.state() == .wait_sh)
                return error.UnexpectedRecord;
            const dec = try handshake.decryptProtected(&self.rx, record);
            switch (dec.content_type) {
                .handshake => {
                    if (dec.content.len == 0) return error.UnexpectedMessage;
                    try self.processFlightInPlace(dec.content, self.core.policy, retired);
                    return if (self.state() == .send_finished)
                        try self.clientFinishedInPlace(out, retired)
                    else
                        null;
                },
                .alert => return self.processHandshakeAlert(.handshake, dec.content),
                else => return error.UnexpectedRecord,
            }
        },
        .alert => return self.processHandshakeAlert(
            .plaintext,
            record[frame.header_len..][0..hdr.length()],
        ),
        else => return error.UnexpectedRecord,
    }
}

fn processHandshakeAlert(
    self: *ClientHandshake,
    provided: Level,
    content: []const u8,
) ProcessError!?[]const u8 {
    var slots: [2]level.Output = undefined;
    self.core.queue = .init(&slots);
    try self.core.provideAlert(provided, content);
    self.discardCoreOutputs();
    const parsed = try alert.parse(content);
    if (parsed.isCloseNotify()) return null;
    return error.PeerAlert;
}

fn validateHrrOffer(self: *const ClientHandshake, msg: []const u8) HelloRetryRequestError!void {
    const waiting = &self.core.phase.wait_server_hello;
    const parsed = try server_hello.parseHelloRetryRequestWithSessionIdEcho(
        msg,
        waiting.offer.legacy_session_id.constSlice(),
    );
    if (!waiting.offer.suites.contains(parsed.cipher_suite))
        return error.UnsupportedCipherSuite;
    const group = parsed.selected_group orelse return error.IllegalParameter;
    if (!waiting.offer.groups.contains(group)) return error.UnsupportedKeyShareGroup;
    if (waiting.offer.key_shares.contains(group)) return error.IllegalParameter;
}

/// Process one server-flight payload in place. The caller owns the staged
/// copy: `handleHandshakeRecord` already staged, and public `processFlight`
/// stages once so only one copy of the engine is live on the stack.
fn processFlightInPlace(
    self: *ClientHandshake,
    payload: []const u8,
    policy: certificate.Policy,
    retired: *RetiredLayers,
) FlightError!void {
    self.core.policy = policy;
    var slots: [8]level.Output = undefined;
    self.core.queue = .init(&slots);
    if (self.handshake_buf.len != 0) {
        try self.appendHandshakeFragment(payload);
        try self.processFlightBuffer(retired);
    } else {
        try self.processFlightBytes(payload, retired);
    }
    self.discardCoreOutputs();
}

pub fn processFlight(
    self: *ClientHandshake,
    payload: []const u8,
    policy: certificate.Policy,
) FlightError!void {
    assert(self.lifecycle == .active);
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: RetiredLayers = .{};
    errdefer retired.secureZeroMovedFrom();
    staged.processFlightInPlace(payload, policy, &retired) catch |err| {
        if (err == error.MissingRequiredExtension)
            self.core.missing_extension = staged.core.missing_extension;
        return err;
    };
    retired.deinit();
    self.* = staged;
}

fn processFlightBytes(
    self: *ClientHandshake,
    payload: []const u8,
    retired: *RetiredLayers,
) FlightError!void {
    if (payload.len == 0) return error.UnexpectedMessage;
    var reader: HandshakeReader = .init(payload);
    while (true) {
        const msg = reader.next() catch |err| switch (err) {
            error.UnexpectedEof => {
                try self.stashHandshakeFragment(payload[reader.r.end..]);
                return;
            },
        } orelse return;
        try self.processFlightMessage(msg, retired);
        if (self.state() == .send_finished) {
            if (reader.r.remaining().len != 0) return error.UnexpectedMessage;
            return;
        }
    }
}

fn processFlightBuffer(self: *ClientHandshake, retired: *RetiredLayers) FlightError!void {
    var reader: HandshakeReader = .init(self.handshake_buf.constSlice());
    while (true) {
        const msg = reader.next() catch |err| switch (err) {
            error.UnexpectedEof => {
                const partial = self.handshake_buf.constSlice()[reader.r.end..];
                self.handshake_buf.retainFrom(partial) catch unreachable;
                return;
            },
        } orelse {
            self.handshake_buf.clear();
            return;
        };
        try self.processFlightMessage(msg, retired);
        if (self.state() == .send_finished) {
            if (reader.r.remaining().len != 0) return error.UnexpectedMessage;
            self.handshake_buf.clear();
            return;
        }
    }
}

fn processFlightMessage(
    self: *ClientHandshake,
    msg: HandshakeReader.Message,
    retired: *RetiredLayers,
) FlightError!void {
    const before = self.core.state();
    self.core.provideHandshake(.handshake, msg.raw) catch |err| return switch (err) {
        error.WrongLevel => error.UnexpectedMessage,
        else => err,
    };
    if (before == .wait_certificate and msg.type == .certificate)
        try self.retainPeerCertificate(msg.raw);
    if (before == .wait_encrypted_extensions) {
        if (self.peer_extensions) |sink| sink.* = self.core.extension_sink;
        // RFC 8449 §4 requires the server's response before either direction
        // changes. The response also activates the client's offered RX limit
        // for the rest of this handshake epoch and every later epoch.
        if (self.core.serverRecordSizeLimit() != null) {
            self.rx.inner_limit = @min(
                self.core.record_size_limit orelse default_inner_limit,
                default_inner_limit,
            );
        }
        self.tx.inner_limit = @min(
            self.core.serverRecordSizeLimit() orelse default_inner_limit,
            default_inner_limit,
        );
        if (self.core.earlyDataStatus() == .accepted and self.early_tx == null)
            return error.UnexpectedMessage;
        if (self.core.earlyDataStatus() == .not_accepted) {
            assert(retired.early == null);
            retired.early = self.early_tx;
            self.secureZeroEarlyTxMovedFrom();
        }
    }
}

fn retainPeerCertificate(self: *ClientHandshake, msg: []const u8) FlightError!void {
    if (self.peer_certificate.buffer.len == 0) return;
    self.peer_certificate.retainFrom(msg) catch return error.HandshakeBufferTooShort;
    self.peer_chain.clear();
    var reader: wiremod.Reader = .init(self.peer_certificate.constSlice());
    reader.assumeSkip(4);
    reader.assumeSkip(reader.assumeRead(u8));
    const list_len = reader.assumeRead(u24);
    const list_end = reader.end + list_len;
    while (reader.end < list_end) {
        const cert_len = reader.assumeRead(u24);
        const cert_der = reader.assumeReadSlice(cert_len);
        reader.assumeSkip(reader.assumeRead(u16));
        self.peer_chain.append(cert_der) catch unreachable;
    }
    assert(reader.end == list_end);
}

fn appendHandshakeFragment(self: *ClientHandshake, payload: []const u8) FlightError!void {
    self.handshake_buf.appendSlice(payload) catch return error.HandshakeBufferTooShort;
}

fn stashHandshakeFragment(self: *ClientHandshake, fragment: []const u8) FlightError!void {
    if (self.handshake_buf.buffer.len == 0) return error.UnexpectedEof;
    self.handshake_buf.clear();
    self.handshake_buf.appendSlice(fragment) catch return error.HandshakeBufferTooShort;
}

pub const ClientFinishedError = SendError || CoreError || error{
    EarlyDataUnsupported,
    SignatureSchemeNotOffered,
};

/// Emit the client Finished in place on the already-staged engine. The
/// caller owns rollback: `handleHandshakeRecord` staged once, and public
/// `clientFinished` stages once around this call.
fn clientFinishedInPlace(
    self: *ClientHandshake,
    out: []u8,
    retired: *RetiredLayers,
) ClientFinishedError![]const u8 {
    assert(self.state() == .send_finished);
    var slots: [8]level.Output = undefined;
    self.core.queue = .init(&slots);
    var out_pos: u32 = 0;
    if (self.core.earlyDataAccepted()) {
        out_pos = try self.sendEndOfEarlyData(out, retired);
        self.core.queue = .init(&slots);
    } else if (self.early_tx != null) {
        assert(retired.early == null);
        retired.early = self.early_tx;
        self.secureZeroEarlyTxMovedFrom();
    }
    var plaintext: [frame.max_plaintext_len]u8 = undefined;
    defer crypto.secureZero(u8, &plaintext);
    _ = self.core.sendClientFinished(&plaintext) catch |err| return switch (err) {
        error.NoCommonSignatureScheme => error.SignatureSchemeNotOffered,
        else => err,
    };
    const flight_len = self.drainCoreMessageBytes();
    var app_secrets = self.core.applicationSecrets().?;
    defer app_secrets.secureZero();
    const layers = try makeRecordLayers(
        self.core.selectedSuite().?,
        &app_secrets,
        self.rx.inner_limit,
        self.tx.inner_limit,
    );
    errdefer {
        var owned = layers;
        owned.rx.deinit();
        owned.tx.deinit();
    }
    const record = try encryptClientFlight(
        &self.tx,
        plaintext[0..flight_len],
        out[out_pos..],
    );
    assert(retired.rx == null);
    assert(retired.tx == null);
    retired.rx = self.rx;
    retired.tx = self.tx;
    self.rx = layers.rx;
    self.tx = layers.tx;
    return out[0 .. out_pos + record.len];
}

/// Encrypt the client's second flight into one or more handshake records so a
/// negotiated RFC 8449 record_size_limit cannot make a client-authenticated
/// handshake fail with PlaintextTooLarge. Each record's TLSInnerPlaintext is
/// bounded by the current TX epoch's limit. RFC 8449 §4.
fn encryptClientFlight(
    tx: *RecordLayer.Tx,
    plaintext: []const u8,
    out: []u8,
) RecordLayer.EncryptError![]const u8 {
    assert(plaintext.len != 0);
    const content_limit: usize = @as(usize, tx.inner_limit) - 1;
    if (plaintext.len <= content_limit)
        return tx.encrypt(.handshake, plaintext, out);
    const record_count = @divFloor(plaintext.len - 1, content_limit) + 1;
    const total_len = plaintext.len + record_count * RecordLayer.overhead;
    if (out.len < total_len) return error.BufferTooShort;
    var offset: usize = 0;
    var out_offset: usize = 0;
    while (offset < plaintext.len) {
        const chunk_len = @min(content_limit, plaintext.len - offset);
        const record = try tx.encrypt(
            .handshake,
            plaintext[offset..][0..chunk_len],
            out[out_offset..],
        );
        assert(record.len == chunk_len + RecordLayer.overhead);
        offset += chunk_len;
        out_offset += record.len;
    }
    return out[0..out_offset];
}

pub fn clientFinished(self: *ClientHandshake, out: []u8) ClientFinishedError![]const u8 {
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: RetiredLayers = .{};
    errdefer retired.secureZeroMovedFrom();
    const record = try staged.clientFinishedInPlace(out, &retired);
    retired.deinit();
    self.* = staged;
    return record;
}

fn sendEndOfEarlyData(
    self: *ClientHandshake,
    out: []u8,
    retired: *RetiredLayers,
) ClientFinishedError!u32 {
    var msg: [4]u8 = undefined;
    _ = try self.core.sendEndOfEarlyData(&msg);
    const record = try self.early_tx.?.encrypt(.handshake, &msg, out);
    assert(retired.early == null);
    retired.early = self.early_tx;
    self.secureZeroEarlyTxMovedFrom();
    self.discardCoreOutputs();
    return @intCast(record.len);
}

fn drainCoreMessageBytes(self: *ClientHandshake) u32 {
    var len: u32 = 0;
    while (self.core.next()) |output| switch (output) {
        .message => |msg| len += @intCast(msg.bytes.len),
        else => {},
    };
    self.core.queue = .init(&.{});
    return len;
}

pub fn clientFinishedMessage(
    self: *ClientHandshake,
    out: []u8,
) ClientFinishedError![]const u8 {
    assert(self.state() == .send_finished);
    if (self.core.earlyDataAccepted()) return error.EarlyDataUnsupported;
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    staged.secureZeroEarlyTxMovedFrom();
    var slots: [8]level.Output = undefined;
    staged.core.queue = .init(&slots);
    _ = staged.core.sendClientFinished(out) catch |err| return switch (err) {
        error.NoCommonSignatureScheme => error.SignatureSchemeNotOffered,
        else => err,
    };
    const flight_len = staged.drainCoreMessageBytes();
    var app_secrets = staged.core.applicationSecrets().?;
    defer app_secrets.secureZero();
    const layers = try makeRecordLayers(
        staged.core.selectedSuite().?,
        &app_secrets,
        staged.rx.inner_limit,
        staged.tx.inner_limit,
    );
    staged.rx = layers.rx;
    staged.tx = layers.tx;
    self.rx.deinit();
    self.tx.deinit();
    if (self.early_tx) |*early| early.deinit();
    self.* = staged;
    return out[0..flight_len];
}

pub const ReceiveError = RecordLayer.DecryptError || CoreError || alert.ParseError ||
    error{ UnexpectedRecord, PeerAlert };

pub fn receiveRecord(self: *ClientHandshake, record: []u8) ReceiveError!ReceiveEvent {
    assert(self.isConnected());
    return handshake.clientReceiveRecord(self, record);
}

pub fn receiveKtlsRecord(
    self: *ClientHandshake,
    content_type: frame.ContentType,
    content: []u8,
) ReceiveError!ReceiveEvent {
    assert(self.isConnected());
    return handshake.clientReceivePlaintext(self, content_type, content);
}

pub fn sendKeyUpdate(
    self: *ClientHandshake,
    out: []u8,
    request: KeyUpdateRequest,
) SendError![]const u8 {
    assert(self.isConnected());
    return handshake.clientSendKeyUpdate(self, out, request);
}

pub fn ratchetKtlsTx(
    self: *ClientHandshake,
    request: KeyUpdateRequest,
) SendError!void {
    assert(self.isConnected());
    return handshake.ratchetKtlsTx(.client, self, request);
}

// Test-only helper: derive a standalone bidirectional layer from traffic
// secret bytes at the metadata of a live directional layer, so tests can
// mirror either epoch without the directional layer carrying a raw key copy.
fn testMirrorLayer(
    suite: CipherSuite,
    bytes: []const u8,
    iv: aead.Iv,
    seq: u64,
    inner_limit: u16,
) aead.Error!RecordLayer {
    return switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => blk: {
            const H = hkdf.HkdfSha256;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeRecordLayer(suite, secret);
            layer.iv = iv;
            layer.seq = seq;
            layer.inner_limit = inner_limit;
            break :blk layer;
        },
        .aes_256_gcm_sha384 => blk: {
            const H = hkdf.HkdfSha384;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeRecordLayer(suite, secret);
            layer.iv = iv;
            layer.seq = seq;
            layer.inner_limit = inner_limit;
            break :blk layer;
        },
    };
}

/// Test-only helper: a standalone bidirectional layer keyed like this engine's
/// current RX epoch, for tests that craft or inspect peer records.
fn testPeerLayerFromRx(self: *const ClientHandshake) aead.Error!RecordLayer {
    const suite = self.core.selectedSuite().?;
    var secrets = if (self.isConnected())
        self.core.applicationSecrets().?
    else
        self.core.handshakeSecrets().?;
    defer secrets.secureZero();
    return testMirrorLayer(
        suite,
        secrets.server[0..secrets.len],
        self.rx.iv,
        self.rx.seq,
        self.rx.inner_limit,
    );
}

/// Test-only helper: a standalone bidirectional layer keyed like this engine's
/// current TX epoch.
fn testPeerLayerFromTx(self: *const ClientHandshake) aead.Error!RecordLayer {
    const suite = self.core.selectedSuite().?;
    var secrets = if (self.isConnected())
        self.core.applicationSecrets().?
    else
        self.core.handshakeSecrets().?;
    defer secrets.secureZero();
    return testMirrorLayer(
        suite,
        secrets.client[0..secrets.len],
        self.tx.iv,
        self.tx.seq,
        self.tx.inner_limit,
    );
}

// RFC 8448 §3 raw handshake messages (4-byte handshake header included, no
// record framing), shared across the transcript and key-schedule tests.
const rfc8448_client_hello = [_]u8{
    0x01, 0x00, 0x00, 0xc0, 0x03, 0x03, 0xcb, 0x34,
    0xec, 0xb1, 0xe7, 0x81, 0x63, 0xba, 0x1c, 0x38,
    0xc6, 0xda, 0xcb, 0x19, 0x6a, 0x6d, 0xff, 0xa2,
    0x1a, 0x8d, 0x99, 0x12, 0xec, 0x18, 0xa2, 0xef,
    0x62, 0x83, 0x02, 0x4d, 0xec, 0xe7, 0x00, 0x00,
    0x06, 0x13, 0x01, 0x13, 0x03, 0x13, 0x02, 0x01,
    0x00, 0x00, 0x91, 0x00, 0x00, 0x00, 0x0b, 0x00,
    0x09, 0x00, 0x00, 0x06, 0x73, 0x65, 0x72, 0x76,
    0x65, 0x72, 0xff, 0x01, 0x00, 0x01, 0x00, 0x00,
    0x0a, 0x00, 0x14, 0x00, 0x12, 0x00, 0x1d, 0x00,
    0x17, 0x00, 0x18, 0x00, 0x19, 0x01, 0x00, 0x01,
    0x01, 0x01, 0x02, 0x01, 0x03, 0x01, 0x04, 0x00,
    0x23, 0x00, 0x00, 0x00, 0x33, 0x00, 0x26, 0x00,
    0x24, 0x00, 0x1d, 0x00, 0x20, 0x99, 0x38, 0x1d,
    0xe5, 0x60, 0xe4, 0xbd, 0x43, 0xd2, 0x3d, 0x8e,
    0x43, 0x5a, 0x7d, 0xba, 0xfe, 0xb3, 0xc0, 0x6e,
    0x51, 0xc1, 0x3c, 0xae, 0x4d, 0x54, 0x13, 0x69,
    0x1e, 0x52, 0x9a, 0xaf, 0x2c, 0x00, 0x2b, 0x00,
    0x03, 0x02, 0x03, 0x04, 0x00, 0x0d, 0x00, 0x20,
    0x00, 0x1e, 0x04, 0x03, 0x05, 0x03, 0x06, 0x03,
    0x02, 0x03, 0x08, 0x04, 0x08, 0x05, 0x08, 0x06,
    0x04, 0x01, 0x05, 0x01, 0x06, 0x01, 0x02, 0x01,
    0x04, 0x02, 0x05, 0x02, 0x06, 0x02, 0x02, 0x02,
    0x00, 0x2d, 0x00, 0x02, 0x01, 0x01, 0x00, 0x1c,
    0x00, 0x02, 0x40, 0x01,
};

const rfc8448_server_hello = [_]u8{
    0x02, 0x00, 0x00, 0x56, 0x03, 0x03, 0xa6, 0xaf,
    0x06, 0xa4, 0x12, 0x18, 0x60, 0xdc, 0x5e, 0x6e,
    0x60, 0x24, 0x9c, 0xd3, 0x4c, 0x95, 0x93, 0x0c,
    0x8a, 0xc5, 0xcb, 0x14, 0x34, 0xda, 0xc1, 0x55,
    0x77, 0x2e, 0xd3, 0xe2, 0x69, 0x28, 0x00, 0x13,
    0x01, 0x00, 0x00, 0x2e, 0x00, 0x33, 0x00, 0x24,
    0x00, 0x1d, 0x00, 0x20, 0xc9, 0x82, 0x88, 0x76,
    0x11, 0x20, 0x95, 0xfe, 0x66, 0x76, 0x2b, 0xdb,
    0xf7, 0xc6, 0x72, 0xe1, 0x56, 0xd6, 0xcc, 0x25,
    0x3b, 0x83, 0x3d, 0xf1, 0xdd, 0x69, 0xb1, 0xb0,
    0x4e, 0x75, 0x1f, 0x0f, 0x00, 0x2b, 0x00, 0x02,
    0x03, 0x04,
};

// RFC 8446 §4.4.1 — Transcript-Hash over handshake messages.
// Vector from RFC 8448 §3 (simple 1-RTT handshake, TLS_AES_128_GCM_SHA256):
// SHA-256(ClientHello || ServerHello) =
//   860c06edc07858ee8e78f0e7428c58edd6b43f2ca3e6e95f02ed063cf0e1cad8
test "transcript hash: RFC 8448 §3 ClientHello || ServerHello" {
    var hs: ClientHandshake = .init(try testConfig(.{ .secret_key = .zero, .public_key = .zero }));
    defer hs.deinit();
    hs.core.suite.update(&rfc8448_client_hello);
    hs.core.suite.update(&rfc8448_server_hello);

    // Still buffering (no ServerHello processed); check the SHA-256 candidate.
    const th = hs.core.suite.buffering.sha256.peek();
    try testing.expectEqualSlices(u8, &.{
        0x86, 0x0c, 0x06, 0xed, 0xc0, 0x78, 0x58, 0xee,
        0x8e, 0x78, 0xf0, 0xe7, 0x42, 0x8c, 0x58, 0xed,
        0xd6, 0xb4, 0x3f, 0x2c, 0xa3, 0xe6, 0xe9, 0x5f,
        0x02, 0xed, 0x06, 0x3c, 0xf0, 0xe1, 0xca, 0xd8,
    }, &th);
}

// RFC 8446 §7.1 — handshake key schedule driven by the live transcript.
// Vectors from RFC 8448 §3. The DHE shared secret and the resulting server
// handshake write_key / write_iv and server finished_key are ground truth.
test "deriveHandshakeKeys: RFC 8448 §3 server handshake key/iv/finished" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var rx_mirror = try hs.testPeerLayerFromRx();
    defer rx_mirror.deinit();
    var tx_mirror = try hs.testPeerLayerFromTx();
    defer tx_mirror.deinit();

    // server_write_key
    try testing.expectEqualSlices(u8, &.{
        0x3f, 0xce, 0x51, 0x60, 0x09, 0xc2, 0x17, 0x27,
        0xd0, 0xf2, 0xe4, 0xe8, 0x6e, 0xe4, 0x03, 0xbc,
    }, &rx_mirror.aead.aes_128_gcm_sha256.data);
    // server_write_iv
    try testing.expectEqualSlices(u8, &.{
        0x5d, 0x31, 0x3e, 0xb2, 0x67, 0x12, 0x76, 0xee,
        0x13, 0x00, 0x0b, 0x30,
    }, &rx_mirror.iv.data);
    // server finished_key (retained in the arm)
    var finished_key = hs.core.suite.sha256.serverFinishedKey();
    defer finished_key.secureZero();
    try testing.expectEqualSlices(u8, &.{
        0x00, 0x8d, 0x3b, 0x66, 0xf8, 0x16, 0xea, 0x55,
        0x9f, 0x96, 0xb5, 0x37, 0xe8, 0x85, 0xc3, 0x1f,
        0xc0, 0x68, 0xbf, 0x49, 0x2c, 0x65, 0x2f, 0x01,
        0xf2, 0x88, 0xa1, 0xd8, 0xcd, 0xc1, 0x9f, 0xc8,
    }, &finished_key.data);
}

// Shared by tests that hold at most one certificate-verifying client at a
// time; the runner executes tests sequentially and the caller owns wiping
// this lent storage.
var test_leaf_key_storage: [leaf_key_storage_len]u8 = undefined;

// RFC 8448 §3 client ephemeral X25519 keypair (secret + the public from the
// ClientHello key_share).
fn testConfig(keypair: x25519.KeyPair) !Config {
    return .{
        .keypairs = try .init(keypair),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .leaf_key_storage = &test_leaf_key_storage,
    };
}

const p256_client_seed: p256.SecretKey = .init(.{
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
    0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
    0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
    0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
});

const p256_server_seed: p256.SecretKey = .init(.{
    0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27,
    0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f,
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
    0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f,
});

const rfc8448_client_keypair: x25519.KeyPair = .{
    .secret_key = .init(.{
        0x49, 0xaf, 0x42, 0xba, 0x7f, 0x79, 0x94, 0x85,
        0x2d, 0x71, 0x3e, 0xf2, 0x78, 0x4b, 0xcb, 0xca,
        0xa7, 0x91, 0x1d, 0xe2, 0x6a, 0xdc, 0x56, 0x42,
        0xcb, 0x63, 0x45, 0x40, 0xe7, 0xea, 0x50, 0x05,
    }),
    .public_key = .init(.{
        0x99, 0x38, 0x1d, 0xe5, 0x60, 0xe4, 0xbd, 0x43,
        0xd2, 0x3d, 0x8e, 0x43, 0x5a, 0x7d, 0xba, 0xfe,
        0xb3, 0xc0, 0x6e, 0x51, 0xc1, 0x3c, 0xae, 0x4d,
        0x54, 0x13, 0x69, 0x1e, 0x52, 0x9a, 0xaf, 0x2c,
    }),
};

// RFC 8446 §4.1.3, §7.1 — ServerHello processing end to end: parse, absorb,
// X25519 DHE, key schedule. The installed rx RecordLayer must carry the
// RFC 8448 §3 server handshake write key, proving the X25519 + key-schedule
// integration (not just isolated derivation from a literal shared secret).
test "processServerHello: RFC 8448 §3 installs server handshake keys" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    try hs.processServerHello(&rfc8448_server_hello);

    try testing.expectEqual(.wait_ee, hs.state());
    var mirror = try hs.testPeerLayerFromRx();
    defer mirror.deinit();
    try testing.expectEqualSlices(u8, &.{
        0x3f, 0xce, 0x51, 0x60, 0x09, 0xc2, 0x17, 0x27,
        0xd0, 0xf2, 0xe4, 0xe8, 0x6e, 0xe4, 0x03, 0xbc,
    }, &mirror.aead.aes_128_gcm_sha256.data);
}

// RFC 8446 §4.2.8.2, §7.4.2 — the client accepts a secp256r1 ServerHello
// key_share it offered in ClientHello and derives handshake traffic keys.
test "processServerHello: accepts secp256r1 key_share" {
    const client_p256 = try p256.KeyPair.generateDeterministic(p256_client_seed);
    const server_p256 = try p256.KeyPair.generateDeterministic(p256_server_seed);
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = .initWithP256(rfc8448_client_keypair, client_p256),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = hs.core.keypairs.?.x25519.public_key,
        .public_key_p256 = hs.core.keypairs.?.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    hs.injectClientHello(ch);

    var sh_buf: [192]u8 = undefined;
    // The client offered P-256, so the ServerHello answers with it.
    const server_ks: server_hello.KeyShare = .{ .secp256r1 = &server_p256.public_key.data };
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
    );
    try hs.processServerHello(sh);
    try testing.expectEqual(.wait_ee, hs.state());
}

// RFC 8446 §4.2.8.2, §6.2 — malformed P-256 key_exchange is illegal_parameter.
test "processServerHello: rejects invalid secp256r1 point" {
    const client_p256 = try p256.KeyPair.generateDeterministic(p256_client_seed);
    var bad_p256: p256.PublicKey = .init(@splat(0));
    bad_p256.data[0] = 0x04;
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = .initWithP256(rfc8448_client_keypair, client_p256),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = hs.core.keypairs.?.x25519.public_key,
        .public_key_p256 = hs.core.keypairs.?.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    hs.injectClientHello(ch);

    var sh_buf: [192]u8 = undefined;
    const bad_ks: server_hello.KeyShare = .{ .secp256r1 = &bad_p256.data };
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &bad_ks,
    );
    try testing.expectError(error.IdentityElement, hs.processServerHello(sh));
    try testing.expectEqual(.illegal_parameter, alert.alertForError(error.IdentityElement).?);
}

// RFC 8446 §4.1.3 — ServerHello key_share must select an offered group.
test "processServerHello: rejects unoffered secp256r1 key_share" {
    const server_p256 = try p256.KeyPair.generateDeterministic(p256_server_seed);
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, hs.core.keypairs.?.x25519.public_key);
    hs.injectClientHello(ch);

    var sh_buf: [192]u8 = undefined;
    // A group the client did not offer: X25519 in an approved-only build,
    // P-256 in the default one.
    const offers_x25519 = comptime capabilities.supportsGroup(.client, .x25519);
    const dummy_x25519: x25519.PublicKey = .init(@splat(0x11));
    const server_ks: server_hello.KeyShare = if (offers_x25519)
        .{ .secp256r1 = &server_p256.public_key.data }
    else
        .{ .x25519 = &dummy_x25519.data };
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
    );
    try testing.expectError(error.UnsupportedKeyShareGroup, hs.processServerHello(sh));
}

// RFC 8446 §4.1.3 — ServerHello legacy_session_id_echo must match ClientHello.
test "processServerHello: rejects mismatched session id echo" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var sh_buf: [128]u8 = undefined;
    const sh = try server_hello.encode(
        &sh_buf,
        @splat(0xab),
        &.{0x01},
        .aes_128_gcm_sha256,
        .zero,
    );
    try testing.expectError(error.InvalidSessionIdEcho, hs.processServerHello(sh));
}

// RFC 8446 §4.2.8 — TLS 1.3 DHE negotiation requires a ServerHello key_share.
test "processServerHello: rejects a missing key_share after TLS 1.3 selection" {
    const message = "\x02\x00\x00\x2e\x03\x03" ++ @as([32]u8, @splat(0xab)) ++
        "\x00\x13\x01\x00\x00\x06\x00\x2b\x00\x02\x03\x04";
    try testing.expectError(
        error.MissingExtension,
        server_hello.parseWithSessionIdEcho(message, &.{}),
    );
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    const failure: ServerHelloError = if (hs.processServerHello(message)) |_|
        return error.TestExpectedError
    else |err|
        err;
    try testing.expectEqual(error.MissingExtension, failure);
    try testing.expectEqual(.wait_sh, hs.state());
    var out: [64]u8 = undefined;
    const response = try hs.sendAlert(alert.alertForError(failure).?, &out);
    try expectPlaintextAlert(response, .missing_extension);
}

// RFC 8446 §4.1.3 — ServerHello must select a cipher suite offered by ClientHello.
test "processServerHello: rejects unoffered cipher suite" {
    var hs: ClientHandshake = .init(try testConfig(try .generate()));
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, hs.core.keypairs.?.x25519.public_key);
    // Keep TLS_AES_128_GCM_SHA256 and replace the other recognized suites with unknowns.
    ch_buf[43..47].* = .{ 0x12, 0x34, 0x56, 0x78 };
    hs.injectClientHello(ch);

    var sh_buf: [128]u8 = undefined;
    const sh = try server_hello.encode(&sh_buf, @splat(0xab), &.{}, .aes_256_gcm_sha384, .zero);
    try testing.expectError(error.UnsupportedCipherSuite, hs.processServerHello(sh));

    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.illegal_parameter, &out);
    try expectPlaintextAlert(rec, .illegal_parameter);
}

// RFC 8448 §3 vectors, base64-encoded inside a txtar archive (decoded at test
// time): server_flight.b64 = EE||Cert||CV||Finished plaintext;
// server_flight_record.b64 = the same flight as an encrypted wire record.
//
// The fixture imports live inside the function so the public tls module
// never requires the fixtures module (which is test-only and not included
// in the published tarball). Issue #66.

// Decode a base64 entry from the embedded RFC 8448 archive into `out`.
// Test-only — the fixtures import lives inside the function so the public tls
// module never requires the fixtures module (test-only, not in the published
// tarball). Issue #66.
fn rfc8448Fixture(comptime name: []const u8, out: []u8) []u8 {
    // ziglint-ignore: Z028 -- test-only import; the published tls module
    // must not require the fixtures module (#66).
    const bytes = @import("fixtures").rfc8448.b64(name);
    @memcpy(out[0..bytes.len], bytes);
    return out[0..bytes.len];
}

fn serverEcdsaCertDerForTest() []const u8 {
    // ziglint-ignore: Z028, Z007
    return &@import("fixtures").server_ecdsa_cert_der;
}

fn flightReadyClient() !ClientHandshake {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    errdefer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    return hs;
}

fn expectEncryptedAlert(
    peer: *RecordLayer,
    record: []const u8,
    description: alert.Description,
) !void {
    var buf: [128]u8 = undefined;
    @memcpy(buf[0..record.len], record);
    const dec = try peer.decrypt(buf[0..record.len]);
    try testing.expectEqual(frame.ContentType.alert, dec.content_type);
    const a = try alert.parse(dec.content);
    try testing.expectEqual(alert.Level.fatal, a.level);
    try testing.expectEqual(description, a.description);
}

fn expectPlaintextAlert(record: []const u8, description: alert.Description) !void {
    const hdr = try frame.parseHeader(record);
    try testing.expectEqual(frame.ContentType.alert, hdr.content_type);
    try testing.expectEqual(@as(u16, 2), hdr.length());
    const a = try alert.parse(record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqual(alert.Level.fatal, a.level);
    try testing.expectEqual(description, a.description);
}

fn incrementU24(field: *[3]u8, n: u24) void {
    const value: u24 = (@as(u24, field[0]) << 16) |
        (@as(u24, field[1]) << 8) |
        field[2];
    const updated = value + n;
    field[0] = @intCast(updated >> 16);
    field[1] = @intCast((updated >> 8) & 0xff);
    field[2] = @intCast(updated & 0xff);
}

fn appendLeafCertificateExtensions(msg: []u8, msg_len: usize, extensions: []const u8) []const u8 {
    const ext_len_pos = msg_len - 2;
    @memcpy(msg[msg_len..][0..extensions.len], extensions);
    const ext_len: u16 = @intCast(extensions.len);
    msg[ext_len_pos..][0..2].* = .{ @intCast(ext_len >> 8), @intCast(ext_len & 0xff) };
    incrementU24(msg[1..4], @intCast(extensions.len));
    incrementU24(msg[5..8], @intCast(extensions.len));
    return msg[0 .. msg_len + extensions.len];
}

fn encryptAllZeroInnerForTest(tx: *RecordLayer, inner_len: usize, out: []u8) ![]u8 {
    const total = frame.header_len + inner_len + aead.tag_len;
    const header: frame.Header = .init(.application_data, @intCast(inner_len + aead.tag_len));
    out[0..frame.header_len].* = mem.toBytes(header);
    const inner = out[frame.header_len..][0..inner_len];
    @memset(inner, 0);
    var tag: aead.Tag = undefined;
    const npub = aead.construct(&tx.iv, tx.seq);
    try tx.aead.encrypt(&tx.ctx, inner, &tag, inner, out[0..frame.header_len], &npub);
    out[frame.header_len + inner_len ..][0..aead.tag_len].* = tag.data;
    tx.seq += 1;
    return out[0..total];
}

// RFC 8446 §4.3-§4.4 — the full encrypted flight driven by the live transcript.
// One call exercises EncryptedExtensions parsing, RSA-PSS CertificateVerify
// over the through-Certificate transcript, and the server Finished MAC over the
// through-CertificateVerify transcript — all against genuine RFC 8448 §3 bytes.
// RFC 8448 uses self-contained test certificates; tests that drive the full
// Certificate message opt into signature-only chain handling explicitly.
test "processFlight: stores selected ALPN" {
    var config = try testConfig(rfc8448_client_keypair);
    config.alpn_protocols = &.{ "h2", "http/1.1" };
    var hs: ClientHandshake = .init(config);
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    const ee = [_]u8{
        0x08, 0x00, 0x00, 0x0b,
        0x00, 0x09, 0x00, 0x10,
        0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',
    };
    try hs.processFlight(&ee, hs.core.policy);
    try testing.expectEqualStrings("h2", hs.selectedAlpnProtocol().?);
    try testing.expectEqual(.wait_cert_or_cr, hs.state());
}

test "processFlight: rejects unoffered ALPN" {
    var config = try testConfig(rfc8448_client_keypair);
    config.alpn_protocols = &.{"http/1.1"};
    var hs: ClientHandshake = .init(config);
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    const ee = [_]u8{
        0x08, 0x00, 0x00, 0x0b,
        0x00, 0x09, 0x00, 0x10,
        0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',
    };
    try testing.expectError(error.UnofferedAlpnProtocol, hs.processFlight(&ee, hs.core.policy));
}

test "processFlight: rejects unanchored Certificate by default" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    try testing.expectError(
        error.MissingTrustAnchor,
        hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy),
    );
    try testing.expectEqual(.wait_ee, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(alert.alertForError(error.MissingTrustAnchor).?, &out);
    try expectEncryptedAlert(&peer, rec, .unknown_ca);
}

// RFC 8446 §4.4.2 — server Certificate request_context is always empty.
test "processFlight: rejects non-empty server Certificate request context" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);
    const cert = (try hr.next()).?;

    var bad_cert: [2048]u8 = undefined;
    @memcpy(bad_cert[0..cert.raw.len], cert.raw);
    @memmove(bad_cert[6 .. cert.raw.len + 1], bad_cert[5..cert.raw.len]);
    bad_cert[4] = 1;
    bad_cert[5] = 0xaa;
    incrementU24(bad_cert[1..4], 1);

    try testing.expectError(
        error.UnexpectedCertificateRequestContext,
        hs.processFlight(bad_cert[0 .. cert.raw.len + 1], hs.core.policy),
    );
    try testing.expectEqual(.wait_cert_or_cr, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.illegal_parameter, &out);
    try expectEncryptedAlert(&peer, rec, .illegal_parameter);
}

// RFC 8446 §4.4.2.4 — an empty server Certificate maps to decode_error.
test "processFlight: rejects empty server Certificate list" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);

    const empty_cert = [_]u8{
        @backingInt(HandshakeType.certificate), 0x00, 0x00, 0x04,
        0x00,                                   0x00, 0x00, 0x00,
    };
    try testing.expectError(
        error.EmptyCertificateList,
        hs.processFlight(&empty_cert, hs.core.policy),
    );
    try testing.expectEqual(.wait_cert_or_cr, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.decode_error, &out);
    try expectEncryptedAlert(&peer, rec, .decode_error);
}

// RFC 8446 §4.2 — extension responses not offered in ClientHello abort with
// unsupported_extension.
test "processFlight: rejects unsolicited EncryptedExtensions ALPN" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    const bad_ee = [_]u8{
        @backingInt(HandshakeType.encrypted_extensions), 0x00, 0x00, 0x0b,
        0x00,                                            0x09, 0x00, 0x10,
        0x00,                                            0x05, 0x00, 0x03,
        0x02,                                            'h',  '2',
    };
    try testing.expectError(error.UnsupportedExtension, hs.processFlight(&bad_ee, hs.core.policy));
    try testing.expectEqual(.wait_ee, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(alert.alertForError(error.UnsupportedExtension).?, &out);
    try expectEncryptedAlert(&peer, rec, .unsupported_extension);
}

// RFC 8446 §4.4.2.1 — unrequested CertificateEntry response extensions are
// unsupported_extension failures for the current client policy.
test "processFlight: rejects unrequested server CertificateEntry status_request" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);
    const cert = (try hr.next()).?;

    var bad_cert: [2048]u8 = undefined;
    @memcpy(bad_cert[0..cert.raw.len], cert.raw);
    const ext = [_]u8{ 0x00, 0x05, 0x00, 0x00 };
    const with_ext = appendLeafCertificateExtensions(&bad_cert, cert.raw.len, &ext);

    try testing.expectError(error.UnsupportedExtension, hs.processFlight(with_ext, hs.core.policy));
    try testing.expectEqual(.wait_cert_or_cr, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.unsupported_extension, &out);
    try expectEncryptedAlert(&peer, rec, .unsupported_extension);
}

// RFC 8446 §4.4.2.2 — an unsupported certificate key fails before CertificateVerify.

test "processFlight: RFC 8448 §3 full server flight to connected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);
    try testing.expectEqual(.send_finished, hs.state());
}

// RFC 8446 §4.4 — Finished is the final message in the server authentication
// block; trailing handshake bytes in the same record are unexpected.
test "processFlight: rejects handshake message after server Finished" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight.b64", &flight_buf);
    const extra = [_]u8{ @backingInt(HandshakeType.finished), 0x00, 0x00, 0x00 };
    @memcpy(flight_buf[flight.len..][0..extra.len], &extra);

    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(flight_buf[0 .. flight.len + extra.len], hs.core.policy),
    );
}

// openssl s_server sends each flight message in its own record, so processFlight
// is called once per message with state persisting across calls. The leaf
// public key extracted at Certificate must survive to CertificateVerify.
test "processFlight: handshake message spanning records needs buffer" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight.b64", &flight_buf);
    try testing.expectError(error.UnexpectedEof, hs.processFlight(flight[0..2], hs.core.policy));
}

// RFC 8446 §5.1 — handshake messages MAY be split across records. Caller-owned
// reassembly storage keeps tls allocation-free while supporting large flights.
test "processFlight: reassembles handshake message split across records" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight.b64", &flight_buf);
    try hs.processFlight(flight[0..2], hs.core.policy);
    try testing.expectEqual(@as(usize, 2), hs.handshake_buf.len);
    try hs.processFlight(flight[2..], hs.core.policy);
    try testing.expectEqual(@as(usize, 0), hs.handshake_buf.len);
    try testing.expectEqual(.send_finished, hs.state());
}

// RFC 8446 §4.4, §5.1 — reassembly must not discard a handshake message
// coalesced after the server Finished in the completed record payload.
test "processFlight: buffered path rejects handshake message after server Finished" {
    var hs = try flightReadyClient();
    defer hs.deinit();
    var reassembly: [2048]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });

    var flight_buf: [2048]u8 = undefined;
    const flight = rfc8448Fixture("server_flight.b64", &flight_buf);
    const extra = [_]u8{ @backingInt(HandshakeType.finished), 0x00, 0x00, 0x00 };
    @memcpy(flight_buf[flight.len..][0..extra.len], &extra);

    try hs.processFlight(flight_buf[0..2], hs.core.policy);
    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(flight_buf[2 .. flight.len + extra.len], hs.core.policy),
    );
}

test "processFlight: RFC 8448 §3 flight split one message per record" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    while (try hr.next()) |msg| {
        try hs.processFlight(msg.raw, hs.core.policy);
    }
    try testing.expectEqual(.send_finished, hs.state());
}

// RFC 8446 §4.1.3 — a malformed ServerHello is a decode_error failure.
test "handleRecord: malformed ServerHello is rejected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var sh_record = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x04 } ++ rfc8448_server_hello[0..4].*;
    var out: [64]u8 = undefined;
    try testing.expectError(error.InvalidHandshakeLength, hs.handleRecord(&sh_record, &out));
    try testing.expectEqual(.wait_sh, hs.state());

    const rec = try hs.sendAlert(.decode_error, &out);
    try expectPlaintextAlert(rec, .decode_error);
}

// RFC 8446 §4 — EncryptedExtensions is the first encrypted server flight
// message; Finished in wait_ee is an unexpected_message failure.
test "processFlight: rejects Finished before EncryptedExtensions" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    const bad_finished: [4 + 32]u8 = .{
        @backingInt(HandshakeType.finished), 0x00, 0x00, 0x20,
    } ++ @as([32]u8, @splat(0xaa));
    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(&bad_finished, hs.core.policy),
    );
    try testing.expectEqual(.wait_ee, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, rec, .unexpected_message);
}

// RFC 8446 §4.4.3 — CertificateVerify must appear after Certificate.
test "processFlight: rejects CertificateVerify before Certificate" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);
    _ = (try hr.next()).?; // Certificate
    const cv = (try hr.next()).?;

    try testing.expectError(error.UnexpectedMessage, hs.processFlight(cv.raw, hs.core.policy));
    try testing.expectEqual(.wait_cert_or_cr, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, rec, .unexpected_message);
}

// RFC 8446 §4.4.3 — Finished must not appear before CertificateVerify.
test "processFlight: rejects Finished before CertificateVerify" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);
    const cert = (try hr.next()).?;
    try hs.processFlight(cert.raw, hs.core.policy);
    _ = (try hr.next()).?; // CertificateVerify
    const fin = (try hr.next()).?;

    try testing.expectError(error.UnexpectedMessage, hs.processFlight(fin.raw, hs.core.policy));
    try testing.expectEqual(.wait_cv, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, rec, .unexpected_message);
}

// RFC 8446 §4.2.3, §4.4.2.2 — client chain verification enforces the effective
// certificate-signature offer from ClientHello (signature_algorithms_cert when
// present, else signature_algorithms). Uses an ECDSA P-256 certificate so the
// rejection comes from the client's offer rather than backend capabilities on
// every backend, including native.
test "processFlight: rejects server certificate excluded by signature_algorithms_cert" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;

    // Append signature_algorithms_cert=[ecdsa_secp384r1_sha384] to the RFC 8448
    // ClientHello so ecdsa_secp256r1_sha256 is excluded for certificates while
    // remaining in every backend's capability table.
    const cert_ext = [_]u8{ 0x00, 0x32, 0x00, 0x04, 0x00, 0x02, 0x05, 0x03 };
    var ch_buf: [rfc8448_client_hello.len + cert_ext.len]u8 = undefined;
    @memcpy(ch_buf[0..rfc8448_client_hello.len], &rfc8448_client_hello);
    @memcpy(ch_buf[rfc8448_client_hello.len..], &cert_ext);
    const body_len: u24 = @intCast(ch_buf.len - 4);
    ch_buf[1] = @truncate(body_len >> 16);
    ch_buf[2] = @truncate(body_len >> 8);
    ch_buf[3] = @truncate(body_len);
    const exts_len_off: usize = 49;
    const old_exts_len = memx.readInt(u16, ch_buf[exts_len_off..][0..2]);
    memx.writeInt(
        u16,
        ch_buf[exts_len_off..][0..2],
        old_exts_len + @as(u16, @intCast(cert_ext.len)),
    );

    hs.injectClientHello(&ch_buf);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);

    var ecdsa_cert_buf: [1024]u8 = undefined;
    const ecdsa_cert_msg = try certificate.encode(
        &ecdsa_cert_buf,
        &.{},
        &.{serverEcdsaCertDerForTest()},
    );
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        hs.processFlight(ecdsa_cert_msg, hs.core.policy),
    );
    try testing.expectEqual(
        alert.Description.unsupported_certificate,
        alert.alertForError(error.CertificateSignatureAlgorithmRejected).?,
    );

    // Control: permitting ecdsa_secp256r1_sha256 in signature_algorithms_cert
    // accepts the same ECDSA P-256 certificate.
    var allowed_ch = ch_buf;
    allowed_ch[allowed_ch.len - 2] = 0x04;
    allowed_ch[allowed_ch.len - 1] = 0x03;
    var ok_hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer ok_hs.deinit();
    ok_hs.core.policy.insecure_no_chain_anchor = true;
    ok_hs.injectClientHello(&allowed_ch);
    try ok_hs.processServerHello(&rfc8448_server_hello);
    try ok_hs.processFlight(ee.raw, ok_hs.core.policy);
    try ok_hs.processFlight(ecdsa_cert_msg, ok_hs.core.policy);
}

// RFC 8446 §4.2.3, §4.4.2.2 — when ClientHello omits signature_algorithms_cert,
// client verification falls back to signature_algorithms.
test "processFlight: omitted signature_algorithms_cert falls back to signature_algorithms" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;

    // RFC 8448 ClientHello omits signature_algorithms_cert. Overwrite its
    // signature_algorithms entries with ecdsa_secp384r1_sha384 only, excluding
    // the ECDSA P-256 certificate's ecdsa_secp256r1_sha256 signature.
    var ch_buf = rfc8448_client_hello;
    const sig_algs = @constCast(client_hello.extension(
        &ch_buf,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    var i: usize = 2;
    while (i < sig_algs.len) : (i += 2) {
        memx.writeInt(
            u16,
            sig_algs[i..][0..2],
            @backingInt(SignatureScheme.ecdsa_secp384r1_sha384),
        );
    }

    hs.injectClientHello(&ch_buf);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);

    var ecdsa_cert_buf: [1024]u8 = undefined;
    const ecdsa_cert_msg = try certificate.encode(
        &ecdsa_cert_buf,
        &.{},
        &.{serverEcdsaCertDerForTest()},
    );
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        hs.processFlight(ecdsa_cert_msg, hs.core.policy),
    );
}

// RFC 8446 §4.4.3 — CertificateVerify must use a SignatureScheme offered by
// the client in signature_algorithms.
test "processFlight: rejects unoffered CertificateVerify scheme" {
    var hs = try flightReadyClient();
    defer hs.deinit();
    hs.core.offered_client_signature_schemes.clear();
    hs.core.offered_client_signature_schemes.insert(.ecdsa_secp256r1_sha256);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);
    const cert = (try hr.next()).?;
    try hs.processFlight(cert.raw, hs.core.policy);
    const cv = (try hr.next()).?;

    try testing.expectError(
        error.UnsupportedSignatureScheme,
        hs.processFlight(cv.raw, hs.core.policy),
    );
    try testing.expectEqual(.wait_cv, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const description = alert.alertForError(error.UnsupportedSignatureScheme).?;
    const rec = try hs.sendAlert(description, &out);
    try expectEncryptedAlert(&peer, rec, .illegal_parameter);
}

// RFC 8446 §4.4.3 — a bad CertificateVerify signature is a decrypt_error alert.
test "processFlight: rejects wrong CertificateVerify signature" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);
    const cert = (try hr.next()).?;
    try hs.processFlight(cert.raw, hs.core.policy);
    const cv = (try hr.next()).?;

    var bad_cv: [512]u8 = undefined;
    @memcpy(bad_cv[0..cv.raw.len], cv.raw);
    bad_cv[cv.raw.len - 1] ^= 0xff;
    try testing.expectError(
        error.SignatureVerificationFailed,
        hs.processFlight(bad_cv[0..cv.raw.len], hs.core.policy),
    );
    try testing.expectEqual(.wait_cv, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.decrypt_error, &out);
    try expectEncryptedAlert(&peer, rec, .decrypt_error);
}

// RFC 8446 §4.4.4 — a bad server Finished MAC is a decrypt_error alert.
test "processFlight: rejects wrong server Finished verify_data" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);
    const cert = (try hr.next()).?;
    try hs.processFlight(cert.raw, hs.core.policy);
    const cv = (try hr.next()).?;
    try hs.processFlight(cv.raw, hs.core.policy);
    const fin = (try hr.next()).?;

    var bad_fin: [64]u8 = undefined;
    @memcpy(bad_fin[0..fin.raw.len], fin.raw);
    bad_fin[4] ^= 0xff;
    try testing.expectError(
        error.InvalidVerifyData,
        hs.processFlight(bad_fin[0..fin.raw.len], hs.core.policy),
    );
    try testing.expectEqual(.wait_finished, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.decrypt_error, &out);
    try expectEncryptedAlert(&peer, rec, .decrypt_error);
}

// RFC 8446 §6 — a fatal plaintext alert during wait_sh aborts the handshake
// and records the peer's exact level/description for lastPeerAlert (#85).
test "handleRecord: plaintext fatal alert in wait_sh" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try testing.expect(hs.lastPeerAlert() == null);

    var alert_record = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.PeerAlert, hs.handleRecord(&alert_record, &out));
    try testing.expectEqual(.wait_sh, hs.state());
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        hs.lastPeerAlert(),
    );

    // Deinit + reinitialization of the same engine starts null (#85).
    hs.deinit();
    hs = .init(try testConfig(rfc8448_client_keypair));
    try testing.expect(hs.lastPeerAlert() == null);
}

// RFC 8446 §6 — Alert messages are exactly two bytes. A malformed alert
// record is a parse error, not a peer alert: it must not invent or replace
// the stored lastPeerAlert (#85).
test "handleRecord: malformed alert record does not set or replace lastPeerAlert" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    // 3-byte alert body: rejected by alert.parse as InvalidAlertLength.
    var bad = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x03, 0x02, 0x0a, 0x00 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.InvalidAlertLength, hs.handleRecord(&bad, &out));
    try testing.expect(hs.lastPeerAlert() == null);

    var fatal = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&fatal, &out));
    try testing.expectError(error.InvalidAlertLength, hs.handleRecord(&bad, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §6 — AlertLevel and AlertDescription are non-exhaustive; unknown
// codes are legal on the wire and must be preserved verbatim for diagnostics.
test "handleRecord: unknown alert codes are preserved" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var unknown = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x05, 0xee };
    var out: [64]u8 = undefined;
    try testing.expectError(error.PeerAlert, hs.handleRecord(&unknown, &out));
    try testing.expect(hs.lastPeerAlert() != null);
    const got = hs.lastPeerAlert().?;
    try testing.expectEqual(@as(u8, 5), @backingInt(got.level));
    try testing.expectEqual(@as(u8, 0xee), @backingInt(got.description));
}

// RFC 8446 §6 — a later non-close_notify alert replaces an earlier one;
// close_notify (§6.1) and malformed records leave the stored detail unchanged.
test "handleRecord: lastPeerAlert replaced by later alert, preserved by close/malformed" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    var out: [64]u8 = undefined;

    var first = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 }; // fatal handshake_failure
    try testing.expectError(error.PeerAlert, hs.handleRecord(&first, &out));
    // user_canceled is warning-level but not close_notify (§6.1).
    var second = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x5a };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&second, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .warning, .description = .user_canceled }),
        hs.lastPeerAlert(),
    );

    var close = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x00 };
    try testing.expectEqual(Event.none, try hs.handleRecord(&close, &out));
    var bad = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x03, 0x02, 0x28, 0x00 };
    try testing.expectError(error.InvalidAlertLength, hs.handleRecord(&bad, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .warning, .description = .user_canceled }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §D.4 — CCS before the first ClientHello is outside the compatibility window.
test "handleRecord: rejects ChangeCipherSpec before ClientHello" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §D.4 — a valid compatibility CCS is ignored after ClientHello and
// before the peer Finished.
test "handleRecord: drops valid ChangeCipherSpec after ClientHello" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    var out: [64]u8 = undefined;
    try testing.expectEqual(Event.none, try hs.handleRecord(&ccs, &out));
    try testing.expectEqual(.wait_sh, hs.state());
}

// RFC 8446 §D.4 — a compatibility CCS must carry exactly byte 0x01.
test "handleRecord: rejects malformed ChangeCipherSpec payload" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x02 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §6.2 — encrypted fatal alerts during the server flight abort.
test "handleRecord: encrypted fatal alert during server flight" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    const fatal = [_]u8{ 0x02, 0x28 }; // fatal, handshake_failure
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.alert, &fatal, &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.PeerAlert, hs.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.wait_ee, hs.state());
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §4.6.3 — KeyUpdate is post-handshake only.
test "handleRecord: rejects server KeyUpdate before Finished" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.handshake, &ku, &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, hs.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.wait_ee, hs.state());
}

// RFC 8446 §5 — a record length that exceeds the supplied bytes is incomplete.
test "handleRecord: truncated encrypted flight is rejected" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight_record.b64", &flight_buf);
    var out: [128]u8 = undefined;
    try testing.expectError(
        error.IncompleteRecord,
        hs.handleRecord(flight[0 .. flight.len - 1], &out),
    );
    try testing.expectEqual(.wait_ee, hs.state());
}

// RFC 8446 §5.2 — AEAD authentication failure maps to bad_record_mac.
test "handleRecord: corrupted encrypted flight is rejected" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight_record.b64", &flight_buf);
    flight[flight.len - 1] ^= 0xff;

    var out: [128]u8 = undefined;
    try testing.expectError(error.AuthenticationFailed, hs.handleRecord(flight, &out));
    try testing.expectEqual(.wait_ee, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    const rec = try hs.sendAlert(.bad_record_mac, &out);
    try expectEncryptedAlert(&peer, rec, .bad_record_mac);
}

// RFC 8446 §5.2 — unexpected inner content types are rejected after the handshake.
test "handleRecord: post-handshake unexpected inner content type is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.change_cipher_spec, "bad", &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.connected, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    const alert_rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, alert_rec, .unexpected_message);
}

// RFC 8446 §4.3 — application data is illegal before the handshake completes.
test "handleRecord: encrypted application data during server flight is rejected" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.application_data, "early", &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.wait_ee, hs.state());

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    const alert_rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, alert_rec, .unexpected_message);
}

// RFC 8448 §3 client Finished handshake message (verify_data over the
// transcript through the server Finished).
const rfc8448_client_finished = [_]u8{
    0x14, 0x00, 0x00, 0x20, 0xa8, 0xec, 0x43, 0x6d,
    0x67, 0x76, 0x34, 0xae, 0x52, 0x5a, 0xc1, 0xfc,
    0xeb, 0xe1, 0x1a, 0x03, 0x9e, 0xc1, 0x76, 0x94,
    0xfa, 0xc6, 0xe9, 0x85, 0x27, 0xb6, 0x42, 0xf2,
    0xed, 0xd5, 0xce, 0x61,
};

// A legal 0-RTT handshake must not be reported as a peer protocol error. The
// bare path does not implement early data yet; say so, and say it in a way
// that does not map to `unexpected_message`.
test "clientFinishedMessage: 0-RTT is unsupported, not unexpected_message" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);

    // Simulate a server that accepted 0-RTT for an otherwise complete flight.
    hs.core.phase.server_finished_verified.early_data = .accepted;

    var out: [128]u8 = undefined;
    try testing.expectError(error.EarlyDataUnsupported, hs.clientFinishedMessage(&out));
    try testing.expectEqual(.internal, errors.classify(error.EarlyDataUnsupported));
    try testing.expectEqual(
        alert.Description.internal_error,
        alert.alertForError(error.EarlyDataUnsupported).?,
    );
}

// The bare-message entry must be the same state machine as the record entry:
// same plaintext flight, same key promotion, same terminal state.
test "clientFinishedMessage: bare flight equals what the record path encrypts" {
    var by_record: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer by_record.deinit();
    var by_message: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer by_message.deinit();
    inline for (.{ &by_record, &by_message }) |hs| {
        hs.core.policy.insecure_no_chain_anchor = true;
        hs.injectClientHello(&rfc8448_client_hello);
        try hs.processServerHello(&rfc8448_server_hello);
        var flight_buf: [1024]u8 = undefined;
        try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);
    }

    // Mirror of the handshake-traffic encryptor at seq 0, captured before the
    // record path promotes the layers.
    var peer = try by_record.testPeerLayerFromTx();
    defer peer.deinit();

    var record_out: [128]u8 = undefined;
    const record = try by_record.clientFinished(&record_out);

    var message_out: [128]u8 = undefined;
    const message = try by_message.clientFinishedMessage(&message_out);

    var dec_buf: [128]u8 = undefined;
    @memcpy(dec_buf[0..record.len], record);
    const dec = try peer.decrypt(dec_buf[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, message, dec.content);
    try testing.expectEqualSlices(u8, &rfc8448_client_finished, message);

    try testing.expectEqual(.connected, by_record.state());
    try testing.expectEqual(.connected, by_message.state());
    try testing.expectEqual(by_record.cipherSuite(), by_message.cipherSuite());
}

// RFC 8446 §4.4.4, §7.1 — client Finished + application-key upgrade.
// Capture the client handshake-traffic layer before clientFinished swaps it,
// use it to decrypt the emitted record, and check the plaintext against the
// RFC 8448 §3 client Finished. Also check rx is now the §3 server application
// write key.
test "clientFinished: RFC 8448 §3 emits Finished and upgrades to app keys" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);

    // Mirror of the encryptor: client handshake-traffic key at seq 0.
    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();

    var out: [128]u8 = undefined;
    const record = try hs.clientFinished(&out);
    try testing.expectEqual(.connected, hs.state());

    var dec_buf: [128]u8 = undefined;
    @memcpy(dec_buf[0..record.len], record);
    const dec = try peer.decrypt(dec_buf[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &rfc8448_client_finished, dec.content);

    // rx is now the server application write key (RFC 8448 §3).
    var mirror = try hs.testPeerLayerFromRx();
    defer mirror.deinit();
    try testing.expectEqualSlices(u8, &.{
        0x9f, 0x02, 0x28, 0x3b, 0x6c, 0x9c, 0x07, 0xef,
        0xc2, 0x6b, 0xb9, 0xf2, 0xac, 0x92, 0xe3, 0x56,
    }, &mirror.aead.aes_128_gcm_sha256.data);
}

// RFC 8446 §4.3.2 — CertificateRequest is allowed after EncryptedExtensions;
// with no client credentials configured, the client records the context so it
// can echo it in an empty Certificate before Finished.
test "processFlight: accepts CertificateRequest before server Certificate" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);
    try testing.expectEqual(.wait_cert_or_cr, hs.state());

    const schemes = [_]SignatureScheme{.ecdsa_secp256r1_sha256};
    var cr_buf: [64]u8 = undefined;
    const cr = try certificate_request.encode(&cr_buf, &schemes);
    try hs.processFlight(cr, hs.core.policy);

    try testing.expectEqual(.wait_cert, hs.state());
    try testing.expect(hs.core.phase.wait_certificate.certificate_request != null);
}

// RFC 8446 §4.3.2 — handshake-time CertificateRequest request_context MUST be empty.
test "processFlight: rejects non-empty handshake CertificateRequest context" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.core.policy);

    const cr = [_]u8{
        0x0d, 0x00, 0x00, 0x0c,
        0x01, 0xaa, 0x00, 0x08,
        0x00, 0x0d, 0x00, 0x04,
        0x00, 0x02, 0x04, 0x03,
    };
    try testing.expectError(
        error.UnexpectedCertificateRequestContext,
        hs.processFlight(&cr, hs.core.policy),
    );
    try testing.expectEqual(.wait_cert_or_cr, hs.state());
}

// RFC 8446 §4.4.2, §4.4.4, §7.1 — when the server requests client auth and
// no credentials are configured, the client sends Certificate(empty) then
// Finished while keeping app secrets derived through the server Finished.
test "clientFinished: sends empty Certificate before Finished for CertificateRequest" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);
    hs.core.phase.server_finished_verified.certificate_request = .{ .offered_schemes = .empty };

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();

    var out: [256]u8 = undefined;
    const record = try hs.clientFinished(&out);
    try testing.expectEqual(.connected, hs.state());

    var dec_buf: [256]u8 = undefined;
    @memcpy(dec_buf[0..record.len], record);
    const dec = try peer.decrypt(dec_buf[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{
        0x0b, 0x00, 0x00, 0x04,
        0x00, 0x00, 0x00, 0x00,
    }, dec.content[0..8]);
    try testing.expectEqual(
        HandshakeType.finished,
        @as(HandshakeType, @fromBackingInt(dec.content[8])),
    );

    var mirror = try hs.testPeerLayerFromRx();
    defer mirror.deinit();
    try testing.expectEqualSlices(u8, &.{
        0x9f, 0x02, 0x28, 0x3b, 0x6c, 0x9c, 0x07, 0xef,
        0xc2, 0x6b, 0xb9, 0xf2, 0xac, 0x92, 0xe3, 0x56,
    }, &mirror.aead.aes_128_gcm_sha256.data);
}

// RFC 8446 §4.4.2 — a client with no credentials sends an empty Certificate
// (request_context echoed) before Finished when the server sent
// CertificateRequest. No CertificateVerify is sent.
test "clientFinished: empty CertificateRequest with no credentials still finishes" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);

    // No credentials, but simulate a CertificateRequest: clientFinished must
    // still emit the empty-Certificate + Finished path without hanging.
    hs.core.phase.server_finished_verified.certificate_request = .{ .offered_schemes = .empty };

    var out: [4096]u8 = undefined;
    const record = try hs.clientFinished(&out);
    try testing.expect(record.len > 0);
}

// RFC 8446 §4.4.2, §4.4.3 — Config carries the chain and signer together.
test "client auth: Config stores client credentials" {
    // ziglint-ignore: Z007 -- Fixture imports stay test-local for published packages (#66).
    const fixtures = @import("fixtures");
    var signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.client_ecdsa_scalar[0..32],
    );
    defer signer.deinit();
    var config = try testConfig(rfc8448_client_keypair);
    config.credentials = try .init(.init(&.{&fixtures.client_ecdsa_cert_der}), signer.signer());
    var hs: ClientHandshake = .init(config);
    defer hs.deinit();
    try testing.expect(hs.core.credentials != null);
}

// RFC 8446 §7.2 — KeyUpdate key ratchet. After the handshake, ratchet the
// client (sending) application key one generation and check the re-derived
// write key against the independently-computed next key (see the
// nextTrafficSecret vector in hkdf.zig).
test "ratchetClientKey: RFC 8446 §7.2 next application write key" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);
    var out: [128]u8 = undefined;
    _ = try hs.clientFinished(&out);

    hs.core.suite.ratchetClientSecret();
    var key = hs.core.suite.clientAppKey();
    defer key.secureZero();
    try testing.expectEqualSlices(u8, &.{
        0x38, 0x79, 0xd8, 0x2f, 0x5f, 0x14, 0x05, 0x6e,
        0x62, 0x3f, 0x2c, 0xe5, 0xbf, 0xc6, 0x6f, 0xce,
    }, &key.aes_128_gcm_sha256.data);
}

fn expectHandshakeSecretsZero(suite: *const Suite) !void {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| {
            try testing.expect(mem.allEqual(u8, &s.clientHandshakeSecret().data, 0));
            try testing.expect(mem.allEqual(u8, &s.serverHandshakeSecret().data, 0));
        },
    }
}

// Drive the RFC 8448 §3 handshake to connected; rx/tx carry application keys.
fn connectedTestClient() !ClientHandshake {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    errdefer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);
    var out: [128]u8 = undefined;
    _ = try hs.clientFinished(&out);
    try expectHandshakeSecretsZero(&hs.core.suite);
    return hs;
}

fn connectedTestClientWithReassembly(storage: []u8) !ClientHandshake {
    var config = try testConfig(rfc8448_client_keypair);
    config.reassembly = storage;
    var hs: ClientHandshake = .init(config);
    errdefer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.core.policy);
    var out: [128]u8 = undefined;
    _ = try hs.clientFinished(&out);
    try expectHandshakeSecretsZero(&hs.core.suite);
    return hs;
}

test "handleRecord: application data resets both post-handshake flood counters" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    hs.core.phase.connected.key_update_count = 5;
    hs.core.phase.connected.new_session_ticket_count = 7;

    // The server's sending layer mirrors our rx (server app key, seq 0).
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    var rec_buf: [128]u8 = undefined;
    const app_record = try server_tx.encrypt(.application_data, "ping", &rec_buf);

    var rx_buf: [128]u8 = undefined;
    @memcpy(rx_buf[0..app_record.len], app_record);
    var out: [64]u8 = undefined;
    const ev = try hs.handleRecord(rx_buf[0..app_record.len], &out);
    try testing.expectEqualSlices(u8, "ping", ev.application_data);
    try testing.expectEqual(@as(u8, 0), hs.core.phase.connected.key_update_count);
    try testing.expectEqual(@as(u8, 0), hs.core.phase.connected.new_session_ticket_count);
}

// RFC 8446 §5.1, §5.2, §6.2 — application data advances rx.seq in place and
// resets post-handshake flood counters only when non-empty; decryption and
// post-handshake errors leave rx.seq unchanged, and fatal alerts still record
// lastPeerAlert().
test "receiveRecord: application-data fast path and transactional rollback" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    // Empty application data advances rx.seq without resetting flood counters.
    hs.core.phase.connected.key_update_count = 3;
    hs.core.phase.connected.new_session_ticket_count = 4;
    var wire_buf: [128]u8 = undefined;
    const empty_app = try server_tx.encrypt(.application_data, "", &wire_buf);
    var rec: [128]u8 = undefined;
    @memcpy(rec[0..empty_app.len], empty_app);
    const empty_ev = try hs.receiveRecord(rec[0..empty_app.len]);
    try testing.expectEqual(@as(usize, 0), empty_ev.application_data.len);
    try testing.expectEqual(@as(u64, 1), hs.rx.seq);
    try testing.expectEqual(@as(u8, 3), hs.core.phase.connected.key_update_count);
    try testing.expectEqual(@as(u8, 4), hs.core.phase.connected.new_session_ticket_count);

    // Non-empty application data advances rx.seq and resets flood counters.
    const app = try server_tx.encrypt(.application_data, "ok", &wire_buf);
    @memcpy(rec[0..app.len], app);
    const app_ev = try hs.receiveRecord(rec[0..app.len]);
    try testing.expectEqualStrings("ok", app_ev.application_data);
    try testing.expectEqual(@as(u64, 2), hs.rx.seq);
    try testing.expectEqual(@as(u8, 0), hs.core.phase.connected.key_update_count);
    try testing.expectEqual(@as(u8, 0), hs.core.phase.connected.new_session_ticket_count);

    // Corrupted tag fails AuthenticationFailed and keeps rx.seq unchanged.
    var bad_tx = try hs.testPeerLayerFromRx();
    defer bad_tx.deinit();
    const bad_app = try bad_tx.encrypt(.application_data, "bad", &wire_buf);
    @memcpy(rec[0..bad_app.len], bad_app);
    rec[bad_app.len - 1] ^= 0xff;
    try testing.expectError(error.AuthenticationFailed, hs.receiveRecord(rec[0..bad_app.len]));
    try testing.expectEqual(@as(u64, 2), hs.rx.seq);

    // All-zero inner plaintext fails decryptProtected after seq++ and rolls back rx.seq.
    var zero_tx = try hs.testPeerLayerFromRx();
    defer zero_tx.deinit();
    const zero_inner = try zero_tx.encrypt(@fromBackingInt(0), "", &wire_buf);
    @memcpy(rec[0..zero_inner.len], zero_inner);
    try testing.expectError(error.UnexpectedMessage, hs.receiveRecord(rec[0..zero_inner.len]));
    try testing.expectEqual(@as(u64, 2), hs.rx.seq);

    // Empty handshake fragment fails on the cold control path and rolls back rx.seq.
    var empty_hs_tx = try hs.testPeerLayerFromRx();
    defer empty_hs_tx.deinit();
    const empty_hs = try empty_hs_tx.encrypt(.handshake, "", &wire_buf);
    @memcpy(rec[0..empty_hs.len], empty_hs);
    try testing.expectError(error.UnexpectedMessage, hs.receiveRecord(rec[0..empty_hs.len]));
    try testing.expectEqual(@as(u64, 2), hs.rx.seq);

    // Fatal alert records lastPeerAlert and rolls back rx.seq.
    var alert_tx = try hs.testPeerLayerFromRx();
    defer alert_tx.deinit();
    const fatal_body = [_]u8{
        @backingInt(alert.Level.fatal),
        @backingInt(alert.Description.internal_error),
    };
    const fatal_rec = try alert_tx.encrypt(.alert, &fatal_body, &wire_buf);
    @memcpy(rec[0..fatal_rec.len], fatal_rec);
    try testing.expectError(error.PeerAlert, hs.receiveRecord(rec[0..fatal_rec.len]));
    try testing.expectEqual(@as(u64, 2), hs.rx.seq);
    try testing.expectEqual(alert.Description.internal_error, hs.lastPeerAlert().?.description);
}

// RFC 8446 §5.2, §6.2 — connected handleRecord uses the same application-data
// fast path and preserves rx.seq rollback and lastPeerAlert on errors.
test "handleRecord: connected rollback preserves rx.seq and lastPeerAlert" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var wire_buf: [128]u8 = undefined;
    var rec: [128]u8 = undefined;
    var out: [64]u8 = undefined;

    // Empty handshake fragment rolls back rx.seq.
    var empty_hs_tx = try hs.testPeerLayerFromRx();
    defer empty_hs_tx.deinit();
    const empty_hs = try empty_hs_tx.encrypt(.handshake, "", &wire_buf);
    @memcpy(rec[0..empty_hs.len], empty_hs);
    try testing.expectError(error.UnexpectedMessage, hs.handleRecord(rec[0..empty_hs.len], &out));
    try testing.expectEqual(@as(u64, 0), hs.rx.seq);
    try testing.expect(!hs.hasPendingWrite());

    // Fatal alert records lastPeerAlert and rolls back rx.seq.
    var alert_tx = try hs.testPeerLayerFromRx();
    defer alert_tx.deinit();
    const fatal_body = [_]u8{
        @backingInt(alert.Level.fatal),
        @backingInt(alert.Description.decode_error),
    };
    const fatal_rec = try alert_tx.encrypt(.alert, &fatal_body, &wire_buf);
    @memcpy(rec[0..fatal_rec.len], fatal_rec);
    try testing.expectError(error.PeerAlert, hs.handleRecord(rec[0..fatal_rec.len], &out));
    try testing.expectEqual(@as(u64, 0), hs.rx.seq);
    try testing.expectEqual(alert.Description.decode_error, hs.lastPeerAlert().?.description);
}

// RFC 8446 §4.6.3, §5.2 — RX state is independent from an outstanding TX
// record; a KeyUpdate request ratchets RX without changing TX.
test "receiveRecord: RX progresses while a client TX record is pending" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    var client_out: [64]u8 = undefined;
    _ = try hs.sendApplicationData("blocked", &client_out);
    const tx_before = hs.txKtlsInfo();

    var peer_out: [128]u8 = undefined;
    const app = try server_tx.encrypt(.application_data, "ping", &peer_out);
    var app_record: [64]u8 = undefined;
    @memcpy(app_record[0..app.len], app);
    const app_event = try hs.receiveRecord(app_record[0..app.len]);
    try testing.expectEqualSlices(u8, "ping", app_event.application_data);

    const ku = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x01 };
    const update = try server_tx.encrypt(.handshake, &ku, &peer_out);
    var update_record: [64]u8 = undefined;
    @memcpy(update_record[0..update.len], update);
    const update_event = try hs.receiveRecord(update_record[0..update.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, update_event.key_update);
    try testing.expectEqual(tx_before, hs.txKtlsInfo());

    try testing.expectError(
        error.PendingWrite,
        hs.handleRecord(update_record[0..update.len], &client_out),
    );
}

// RFC 8446 §4.6.3, §5.3 — Linux kTLS supplies one decrypted record and owns
// its sequence number. The client still validates KeyUpdate and ratchets RX.
test "receiveKtlsRecord: client processes kernel-decrypted records" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    const rx_before = hs.rxKtlsInfo();
    const tx_before = hs.txKtlsInfo();
    var app = "ping".*;
    const app_event = try hs.receiveKtlsRecord(.application_data, &app);
    try testing.expectEqualSlices(u8, "ping", app_event.application_data);
    try testing.expectEqual(rx_before, hs.rxKtlsInfo());

    var update = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x01 };
    const update_event = try hs.receiveKtlsRecord(.handshake, &update);
    try testing.expectEqual(KeyUpdateRequest.update_requested, update_event.key_update);
    try testing.expectEqual(tx_before, hs.txKtlsInfo());
    const rx_after = hs.rxKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_before.key[0..rx_before.key_len],
        rx_after.key[0..rx_after.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_after.rec_seq);
    try testing.expect(hs.hasPendingKeyUpdateResponse());
    var blocked_out: [max_out_len]u8 = undefined;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        hs.sendApplicationData("blocked", &blocked_out),
    );
    try hs.ratchetKtlsTx(.update_not_requested);
    try testing.expect(!hs.hasPendingKeyUpdateResponse());
}

// RFC 8446 §5.1 — a KeyUpdate may follow another complete handshake message
// in its record. Linux does not pause when KeyUpdate is not byte zero, so the
// plaintext path must detect it and proactively install the new RX epoch.
test "receiveKtlsRecord: client finds KeyUpdate after NewSessionTicket" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var messages = [_]u8{
        0x04, 0x00, 0x00, 0x11,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x02, 0xaa, 0xbb, 0x00,
        0x02, 0xcc, 0xdd, 0x00,
        0x00, 0x18, 0x00, 0x00,
        0x01, 0x00,
    };
    const rx_before = hs.rxKtlsInfo();
    const event = try hs.receiveKtlsRecord(.handshake, &messages);
    try testing.expectEqual(KeyUpdateRequest.update_not_requested, event.key_update);
    const rx_after = hs.rxKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_before.key[0..rx_before.key_len],
        rx_after.key[0..rx_after.key_len],
    ));
}

// RFC 8446 §4.6.3 — an external record layer sends KeyUpdate under the old TX
// key, then asks the engine to derive the next epoch before later records.
test "ratchetKtlsTx: client advances only an idle TX epoch" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    const tx_before = hs.txKtlsInfo();
    const rx_before = hs.rxKtlsInfo();
    try hs.ratchetKtlsTx(.update_requested);
    const tx_after = hs.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_before.key[0..tx_before.key_len],
        tx_after.key[0..tx_after.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &tx_after.rec_seq);
    try testing.expectEqual(rx_before, hs.rxKtlsInfo());

    try testing.expect(!hs.hasPendingWrite());
    var out: [64]u8 = undefined;
    _ = try hs.sendApplicationData("pending", &out);
    try testing.expect(hs.hasPendingWrite());
    try testing.expectError(error.PendingWrite, hs.ratchetKtlsTx(.update_not_requested));
    hs.completeWrite();
    try testing.expect(!hs.hasPendingWrite());
}

// RFC 8446 §4.6.3 — a server KeyUpdate(update_requested) must ratchet our
// receive key and elicit our own KeyUpdate(update_not_requested), encrypted
// under the old send key. The event surfaces as `.key_update` carrying both
// epoch changes and the response record.
test "handleRecord: server KeyUpdate(update_requested) ratchets rx and responds" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    // Server's sending layer (mirrors our rx at seq 0) and our pre-ratchet
    // send-key mirror to decrypt the response. Capture the server's secret_0
    // before receive() ratchets our rx, so we can advance it independently.
    const server_secret_0 = hs.core.suite.sha256.serverAppSecret().*;
    const rx_ktls_0 = hs.rxKtlsInfo();
    const tx_ktls_0 = hs.txKtlsInfo();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    var client_send_mirror = try hs.testPeerLayerFromTx();
    defer client_send_mirror.deinit();

    const ku = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x01 }; // KeyUpdate(update_requested)
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try server_tx.encrypt(.handshake, &ku, &ku_buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    var out: [64]u8 = undefined;
    const ev = try hs.handleRecord(rx_buf[0..ku_wire.len], &out);

    // The event carries both epoch changes and the response record.
    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(true, ev.key_update.tx);
    const resp = ev.key_update.response.?;
    var resp_buf: [64]u8 = undefined;
    @memcpy(resp_buf[0..resp.len], resp);
    const dec = try client_send_mirror.decrypt(resp_buf[0..resp.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x18, 0x00, 0x00, 0x01, 0x00 }, dec.content);
    hs.completeWrite(); // acknowledge the response was sent
    const rx_ktls_1 = hs.rxKtlsInfo();
    const tx_ktls_1 = hs.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_ktls_0.key[0..rx_ktls_0.key_len],
        rx_ktls_1.key[0..rx_ktls_1.key_len],
    ));
    try testing.expect(!mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_ktls_1.rec_seq);
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &tx_ktls_1.rec_seq);

    // rx ratcheted: a following server record under the next key decrypts.
    // Advance the server's send secret independently (in lockstep with our rx).
    const H = hkdf.HkdfSha256;
    const server_secret_1 = H.nextTrafficSecret(server_secret_0);
    var server_tx_1 = try H.makeRecordLayer(.aes_128_gcm_sha256, server_secret_1);
    defer server_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try server_tx_1.encrypt(.application_data, "after", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev2 = try hs.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "after", ev2.application_data);
}

// RFC 8446 §5.1 — a KeyUpdate must end at a record boundary. Two KeyUpdates
// coalesced in one record is illegal (cf. Go CVE-2026-32283).
test "handleRecord: KeyUpdate not at record boundary is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const ku_t = @backingInt(HandshakeType.key_update);
    const ku_nr = @backingInt(KeyUpdateRequest.update_not_requested);
    const two_kus = [_]u8{
        ku_t, 0x00, 0x00, 0x01, ku_nr,
        ku_t, 0x00, 0x00, 0x01, ku_nr,
    };
    var buf: [64]u8 = undefined;
    const wire_rec = try server_tx.encrypt(.handshake, &two_kus, &buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        hs.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §4.6.3 — KeyUpdateRequest only defines values 0 and 1.
test "handleRecord: invalid server KeyUpdate request is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const invalid_ku = [_]u8{ @backingInt(HandshakeType.key_update), 0x00, 0x00, 0x01, 0x02 };
    var buf: [64]u8 = undefined;
    const wire_rec = try server_tx.encrypt(.handshake, &invalid_ku, &buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.IllegalParameter, hs.handleRecord(rx_buf[0..wire_rec.len], &out));
}

// RFC 8446 §4.6.3 — a server KeyUpdate(update_not_requested) ratchets only
// the receive key; no response is needed. The event surfaces as
// `.key_update` with rx=true, tx=false, response=null.
test "handleRecord: server KeyUpdate(update_not_requested) surfaces key_update rx only" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    const rx_ktls_0 = hs.rxKtlsInfo();
    const tx_ktls_0 = hs.txKtlsInfo();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try server_tx.encrypt(.handshake, &ku, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    var out: [64]u8 = undefined;
    const ev = try hs.handleRecord(rx_buf[0..ku_wire.len], &out);

    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(false, ev.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);

    // RX material changed; TX material unchanged.
    const rx_ktls_1 = hs.rxKtlsInfo();
    const tx_ktls_1 = hs.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_ktls_0.key[0..rx_ktls_0.key_len],
        rx_ktls_1.key[0..rx_ktls_1.key_len],
    ));
    try testing.expectEqualStrings(
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    );
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_ktls_1.rec_seq);
}

// RFC 8446 §5.1 — a post-handshake KeyUpdate split across two records is
// reassembled from the caller buffer and ratchets RX only when complete.
test "receiveRecord: fragmented KeyUpdate reassembles across records" {
    var storage: [64]u8 = undefined;
    var hs = try connectedTestClientWithReassembly(&storage);
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var wire_buf: [128]u8 = undefined;
    const first = try server_tx.encrypt(.handshake, ku[0..2], &wire_buf);
    var rec: [128]u8 = undefined;
    @memcpy(rec[0..first.len], first);
    const ev1 = try hs.receiveRecord(rec[0..first.len]);
    try testing.expect(ev1 == .none);
    try testing.expectEqual(@as(usize, 2), hs.handshake_buf.len);

    const second = try server_tx.encrypt(.handshake, ku[2..], &wire_buf);
    @memcpy(rec[0..second.len], second);
    const ev2 = try hs.receiveRecord(rec[0..second.len]);
    try testing.expectEqual(KeyUpdateRequest.update_not_requested, ev2.key_update);
    try testing.expectEqual(@as(usize, 0), hs.handshake_buf.len);
}

// RFC 8446 §5.1 — without reassembly storage a split post-handshake message
// is rejected, and a partial fragment blocks interleaved application data.
test "receiveRecord: fragmented post-handshake message needs storage and rejects interleaving" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var wire_buf: [128]u8 = undefined;
    const first = try server_tx.encrypt(.handshake, ku[0..2], &wire_buf);
    var rec: [128]u8 = undefined;
    @memcpy(rec[0..first.len], first);
    try testing.expectError(error.UnexpectedEof, hs.receiveRecord(rec[0..first.len]));
    try testing.expectEqual(@as(u64, 0), hs.rx.seq);

    var storage: [64]u8 = undefined;
    hs.handshake_buf = .init(&storage);
    var server_tx2 = try hs.testPeerLayerFromRx();
    defer server_tx2.deinit();
    const first2 = try server_tx2.encrypt(.handshake, ku[0..2], &wire_buf);
    @memcpy(rec[0..first2.len], first2);
    _ = try hs.receiveRecord(rec[0..first2.len]);
    try testing.expectEqual(@as(usize, 2), hs.handshake_buf.len);

    const app = try server_tx2.encrypt(.application_data, "no", &wire_buf);
    @memcpy(rec[0..app.len], app);
    try testing.expectError(error.UnexpectedMessage, hs.receiveRecord(rec[0..app.len]));
}

// RFC 8446 §4.6.1, §5.1 — a NewSessionTicket split across records returns the
// same parsed fields; the extracted session reassembles with its bound buffer.
test "receiveRecord: fragmented NewSessionTicket reassembles on handshake and extracted session" {
    var ticket_raw_buf: [64]u8 = undefined;
    const ticket_raw = try NewSessionTicket.encode(&ticket_raw_buf, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 0xaabbccdd,
        .ticket_nonce = &.{ 0x01, 0x02 },
        .ticket = &.{ 0x10, 0x11, 0x12 },
    });
    const split = 9;
    var storage: [64]u8 = undefined;
    var hs = try connectedTestClientWithReassembly(&storage);
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    var wire_buf: [128]u8 = undefined;
    var rec: [128]u8 = undefined;
    const first = try server_tx.encrypt(.handshake, ticket_raw[0..split], &wire_buf);
    @memcpy(rec[0..first.len], first);
    try testing.expect((try hs.receiveRecord(rec[0..first.len])) == .none);
    const second = try server_tx.encrypt(.handshake, ticket_raw[split..], &wire_buf);
    @memcpy(rec[0..second.len], second);
    const ev = try hs.receiveRecord(rec[0..second.len]);
    try testing.expectEqual(@as(u32, 3600), ev.new_session_ticket.ticket_lifetime);
    try testing.expectEqual(@as(u32, 0xaabbccdd), ev.new_session_ticket.ticket_age_add);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x02 }, ev.new_session_ticket.ticket_nonce);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x11, 0x12 }, ev.new_session_ticket.ticket);

    var session = hs.extractEstablished();
    defer session.deinit();
    try testing.expectEqual(@as(usize, 0), session.post_handshake_buf.buffer.len);
    session.bindPostHandshakeStorage(&storage);
    try testing.expectEqual(@as(usize, 64), session.post_handshake_buf.buffer.len);
    var server_tx2 = try testPeerLayerFromSessionRx(&session);
    defer server_tx2.deinit();
    const s1 = try server_tx2.encrypt(.handshake, ticket_raw[0..split], &wire_buf);
    @memcpy(rec[0..s1.len], s1);
    try testing.expect((try session.receive(rec[0..s1.len])) == .none);
    const s2 = try server_tx2.encrypt(.handshake, ticket_raw[split..], &wire_buf);
    @memcpy(rec[0..s2.len], s2);
    const ev2 = try session.receive(rec[0..s2.len]);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x11, 0x12 }, ev2.new_session_ticket.ticket);
}

// RFC 8446 §4.6.1, §5.1 — a record may finish one ticket and start the next;
// the returned first ticket borrows the reassembly buffer, so the parser must
// not compact the buffer until the next receive call.
test "receiveRecord: ticket returned before trailing fragment stays uncorrupted" {
    var raw1_buf: [64]u8 = undefined;
    var raw2_buf: [64]u8 = undefined;
    const raw1 = try NewSessionTicket.encode(&raw1_buf, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 0x11223344,
        .ticket_nonce = &.{ 0x01, 0x02 },
        .ticket = &.{ 0x10, 0x11, 0x12 },
    });
    const raw2 = try NewSessionTicket.encode(&raw2_buf, .{
        .ticket_lifetime = 7200,
        .ticket_age_add = 0x55667788,
        .ticket_nonce = &.{ 0x03, 0x04 },
        .ticket = &.{ 0x20, 0x21, 0x22, 0x23 },
    });
    const split1 = 9;
    const split2 = 10;

    var storage: [128]u8 = undefined;
    var hs = try connectedTestClientWithReassembly(&storage);
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    var wire_buf: [256]u8 = undefined;
    var rec: [256]u8 = undefined;

    const first = try server_tx.encrypt(.handshake, raw1[0..split1], &wire_buf);
    @memcpy(rec[0..first.len], first);
    try testing.expect((try hs.receiveRecord(rec[0..first.len])) == .none);

    var joined: [128]u8 = undefined;
    const rest1 = raw1[split1..];
    @memcpy(joined[0..rest1.len], rest1);
    @memcpy(joined[rest1.len..][0..split2], raw2[0..split2]);
    const second = try server_tx.encrypt(.handshake, joined[0 .. rest1.len + split2], &wire_buf);
    @memcpy(rec[0..second.len], second);
    const ev1 = try hs.receiveRecord(rec[0..second.len]);
    try testing.expectEqual(@as(u32, 3600), ev1.new_session_ticket.ticket_lifetime);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x02 }, ev1.new_session_ticket.ticket_nonce);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x11, 0x12 }, ev1.new_session_ticket.ticket);

    const third = try server_tx.encrypt(.handshake, raw2[split2..], &wire_buf);
    @memcpy(rec[0..third.len], third);
    const ev2 = try hs.receiveRecord(rec[0..third.len]);
    try testing.expectEqual(@as(u32, 7200), ev2.new_session_ticket.ticket_lifetime);
    try testing.expectEqualSlices(u8, &.{ 0x03, 0x04 }, ev2.new_session_ticket.ticket_nonce);
    try testing.expectEqualSlices(u8, &.{ 0x20, 0x21, 0x22, 0x23 }, ev2.new_session_ticket.ticket);
}

test "extractEstablished: ticket returned before trailing fragment stays uncorrupted" {
    var raw1_buf: [64]u8 = undefined;
    var raw2_buf: [64]u8 = undefined;
    const raw1 = try NewSessionTicket.encode(&raw1_buf, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 0x11223344,
        .ticket_nonce = &.{ 0x01, 0x02 },
        .ticket = &.{ 0x10, 0x11, 0x12 },
    });
    const raw2 = try NewSessionTicket.encode(&raw2_buf, .{
        .ticket_lifetime = 7200,
        .ticket_age_add = 0x55667788,
        .ticket_nonce = &.{ 0x03, 0x04 },
        .ticket = &.{ 0x20, 0x21, 0x22, 0x23 },
    });
    const split1 = 9;
    const split2 = 10;

    var source = try connectedTestClient();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();
    var storage: [128]u8 = undefined;
    session.bindPostHandshakeStorage(&storage);
    var server_tx = try testPeerLayerFromSessionRx(&session);
    defer server_tx.deinit();
    var wire_buf: [256]u8 = undefined;
    var rec: [256]u8 = undefined;

    const first = try server_tx.encrypt(.handshake, raw1[0..split1], &wire_buf);
    @memcpy(rec[0..first.len], first);
    try testing.expect((try session.receive(rec[0..first.len])) == .none);

    var joined: [128]u8 = undefined;
    const rest1 = raw1[split1..];
    @memcpy(joined[0..rest1.len], rest1);
    @memcpy(joined[rest1.len..][0..split2], raw2[0..split2]);
    const second = try server_tx.encrypt(.handshake, joined[0 .. rest1.len + split2], &wire_buf);
    @memcpy(rec[0..second.len], second);
    const ev1 = try session.receive(rec[0..second.len]);
    try testing.expectEqual(@as(u32, 3600), ev1.new_session_ticket.ticket_lifetime);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x02 }, ev1.new_session_ticket.ticket_nonce);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x11, 0x12 }, ev1.new_session_ticket.ticket);

    const third = try server_tx.encrypt(.handshake, raw2[split2..], &wire_buf);
    @memcpy(rec[0..third.len], third);
    const ev2 = try session.receive(rec[0..third.len]);
    try testing.expectEqual(@as(u32, 7200), ev2.new_session_ticket.ticket_lifetime);
    try testing.expectEqualSlices(u8, &.{ 0x03, 0x04 }, ev2.new_session_ticket.ticket_nonce);
    try testing.expectEqualSlices(u8, &.{ 0x20, 0x21, 0x22, 0x23 }, ev2.new_session_ticket.ticket);
}

// RFC 8446 §4.6.3, §7.2 — after a self-initiated sendKeyUpdate(.update_requested),
// TX ratchets inside that call. When the peer's response KeyUpdate(update_not_requested)
// arrives, the event surfaces rx=true, tx=false, response=null.
test "handleRecord: self-initiated sendKeyUpdate response surfaces rx only" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    const tx_ktls_0 = hs.txKtlsInfo();

    // Self-initiated KeyUpdate: TX ratchets inside the call.
    var out: [64]u8 = undefined;
    const ku_resp = try hs.sendKeyUpdate(&out, .update_requested);
    _ = ku_resp;
    hs.completeWrite();
    const tx_ktls_1 = hs.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));

    // Peer responds with KeyUpdate(update_not_requested) under the peer's
    // next TX key (which mirrors our next RX key). Build a mirror of our
    // pre-ratchet RX, then ratchet it to produce the peer's response.
    var peer_tx = try hs.testPeerLayerFromRx();
    defer peer_tx.deinit();
    const ku_nr = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try peer_tx.encrypt(.handshake, &ku_nr, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);

    const ev = try hs.handleRecord(rx_buf[0..ku_wire.len], &out);
    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(false, ev.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);

    // RX material changed again (second ratchet).
    const rx_ktls_1 = hs.rxKtlsInfo();
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_ktls_1.rec_seq);
}

// RFC 8446 §6.1 — close_notify is sent as a warning-level alert.
test "sendAlert: encrypted close_notify after handshake" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();

    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.close_notify, &out);

    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(frame.ContentType.alert, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x00 }, dec.content);
}

test "handleRecord: close_notify returns closed" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const close_notify = [_]u8{ 0x01, 0x00 }; // warning, close_notify
    var buf: [64]u8 = undefined;
    const wire_rec = try server_tx.encrypt(.alert, &close_notify, &buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expect(hs.lastPeerAlert() == null);
    try testing.expectEqual(Event.closed, try hs.handleRecord(rx_buf[0..wire_rec.len], &out));
    // RFC 8446 §6.1 — close_notify is a clean close, not a peer error alert;
    // it must not set lastPeerAlert (#85).
    try testing.expect(hs.lastPeerAlert() == null);
}

// RFC 8446 §6.2 — fatal alerts abort; they are not clean close_notify.
test "handleRecord: fatal alert returns PeerAlert" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const fatal = [_]u8{ 0x02, 0x0a }; // fatal, unexpected_message
    var buf: [64]u8 = undefined;
    const wire_rec = try server_tx.encrypt(.alert, &fatal, &buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.PeerAlert, hs.handleRecord(rx_buf[0..wire_rec.len], &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §4.6.1 — a post-handshake NewSessionTicket is parsed and surfaced
// to the caller as a .new_session_ticket event (the caller calls
// deriveSessionTicket to store resumption material).
test "handleRecord: NewSessionTicket is surfaced as an event" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var next_rx = try hs.core.suite.ratchetServerRx();
    next_rx.inner_limit = hs.rx.inner_limit;
    hs.rx.deinit();
    hs.rx = next_rx;
    var out: [128]u8 = undefined;
    const ticket = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    var wire_buf: [128]u8 = undefined;
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    const record = try server_tx.encrypt(.handshake, &ticket, &wire_buf);
    const ev = try hs.handleRecord(record, &out);
    try testing.expect(ev == .new_session_ticket);
    const nst = ev.new_session_ticket;
    try testing.expectEqual(@as(u32, 0x00000e10), nst.ticket_lifetime);
    try testing.expectEqual(@as(u32, 0x12345678), nst.ticket_age_add);
    try testing.expectEqualSlices(u8, &.{0xaa}, nst.ticket_nonce);
    try testing.expectEqualSlices(u8, &.{0xbb}, nst.ticket);
    try testing.expectEqual(@as(?u32, null), nst.max_early_data_size);

    // The caller can derive a storable SessionTicket (PSK over the
    // resumption_master_secret + nonce).
    const session = try hs.deriveSessionTicket(nst);
    try testing.expectEqual(@as(usize, 1), session.identity.len);
    try testing.expectEqual(@as(u8, 0xbb), session.identity.constSlice()[0]);
    try testing.expectEqual(@as(u32, 0x12345678), session.ticket_age_add);
    try testing.expect(session.psk.len > 0);
}

// RFC 8448 §3/§4 — the live 1-RTT handshake (§3) must derive the
// resumption_master_secret that §4 uses to derive the ticket PSK. The vector
// matches hkdf.zig's standalone HkdfSha256 test, but here it is proven through
// the real clientFinished transcript path.
test "clientFinished: RFC 8448 §4 resumption_master_secret over the live transcript" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    switch (hs.core.suite) {
        .sha256 => |*s| {
            try testing.expect(s.resumptionMasterValid());
            try testing.expectEqualSlices(u8, &.{
                0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
                0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
                0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
                0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
            }, &s.resumptionMasterPrk().data);
            // RFC 8448 §4 ticket nonce is 00 00 -> the PSK used by the resumed
            // handshake.
            const psk = hkdf.HkdfSha256.resumptionPsk(s.resumptionMasterPrk().*, &.{ 0x00, 0x00 });
            try testing.expectEqualSlices(u8, &.{
                0x4e, 0xcd, 0x0e, 0xb6, 0xec, 0x3b, 0x4d, 0x87,
                0xf5, 0xd6, 0x02, 0x8f, 0x92, 0x2c, 0xa4, 0xc5,
                0x85, 0x1a, 0x27, 0x7f, 0xd4, 0x13, 0x11, 0xc9,
                0xe6, 0x2d, 0x2c, 0x94, 0x92, 0xe1, 0xc4, 0xf3,
            }, &psk.data);
        },
        else => return error.UnexpectedSuite,
    }
}

// RFC 8446 §5.1, §4.1.4 — a peer-supplied HRR cookie cannot push ClientHello2
// past the single-record plaintext limit.
test "processHelloRetryRequest rejects an oversized ClientHello2" {
    const group: NamedGroup = .secp256r1_mlkem768;
    if (!capabilities.supportsHybridGroup(.client, group)) return error.SkipZigTest;
    const identity: [16000]u8 = @splat(0x61);
    const psk: [32]u8 = @splat(0x42);
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &.{group}, .initial_key_share = null },
    });
    defer hs.deinit();
    var ch1_out: [frame.max_plaintext_len + frame.header_len]u8 = undefined;
    _ = try hs.startWithPsk(&ch1_out, .{ .external = .{
        .identity = &identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    hs.completeWrite();

    const cookie: [32]u8 = @splat(0x5a);
    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrWithCookieForTest(
        &hrr_buf,
        .aes_128_gcm_sha256,
        group,
        &cookie,
    );
    var ch2_out: [frame.max_plaintext_len + 2048]u8 = undefined;
    try testing.expectError(
        error.ClientHelloTooLarge,
        hs.processHelloRetryRequest(hrr, &ch2_out),
    );
}

const TestPskSelection = enum { declined, selected };

fn advanceZeroRttClientToEe(
    hs: *ClientHandshake,
    server_keypair: x25519.KeyPair,
    selection: TestPskSelection,
    suite: CipherSuite,
) !void {
    // The ServerHello repeats the group the client's first flight carried.
    const offers_x25519 = comptime capabilities.supportsGroup(.client, .x25519);
    var p256_key: p256.KeyPair = undefined;
    const key_share: server_hello.KeyShare = if (offers_x25519)
        .{ .x25519 = &server_keypair.public_key.data }
    else blk: {
        const seed: [32]u8 = @splat(0x5b);
        p256_key = try p256.KeyPair.generateDeterministic(.init(seed));
        break :blk .{ .secp256r1 = &p256_key.public_key.data };
    };
    var sh_buf: [256]u8 = undefined;
    const sh = switch (selection) {
        .declined => try server_hello.encodeWithKeyShare(
            &sh_buf,
            @splat(0xab),
            &.{},
            suite,
            &key_share,
        ),
        .selected => try server_hello.encodeWithKeyShareAndPsk(
            &sh_buf,
            @splat(0xab),
            &.{},
            suite,
            &key_share,
            0,
        ),
    };
    try hs.processServerHello(sh);
}

const accepted_early_data_ee = [_]u8{
    0x08, 0x00, 0x00, 0x06, 0x00, 0x04, 0x00, 0x2a, 0x00, 0x00,
};

// RFC 8446 §4.2.10, §4.5 — a server cannot accept early data when it declined
// the offered PSK; EndOfEarlyData is only valid for accepted 0-RTT.
test "EncryptedExtensions: rejects early_data when server declined PSK" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        try x25519.KeyPair.generate(),
        .declined,
        .aes_128_gcm_sha256,
    );

    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(&accepted_early_data_ee, hs.core.policy),
    );
    try testing.expect(!hs.core.earlyDataAccepted());
}

// RFC 8446 §4.2.10, §4.5 — accepting early data requires installed client
// early traffic keys so the client can send EndOfEarlyData.
test "EncryptedExtensions: rejects early_data without early traffic keys" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        try x25519.KeyPair.generate(),
        .selected,
        .aes_128_gcm_sha256,
    );
    hs.early_tx.?.deinit();
    hs.secureZeroEarlyTxMovedFrom();

    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(&accepted_early_data_ee, hs.core.policy),
    );
    try testing.expect(!hs.core.earlyDataAccepted());
}

// RFC 8446 §4.2.10, §4.5 — 0-RTT is incompatible with HelloRetryRequest, so
// a post-HRR server cannot accept early data.
test "EncryptedExtensions: rejects early_data after HelloRetryRequest" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        try x25519.KeyPair.generate(),
        .selected,
        .aes_128_gcm_sha256,
    );
    hs.core.phase.wait_encrypted_extensions.retry_group = .secp256r1;

    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(&accepted_early_data_ee, hs.core.policy),
    );
    try testing.expect(!hs.core.earlyDataAccepted());
}

// RFC 8446 §4.2.11.2 — a server selecting the offered PSK MUST negotiate a
// cipher suite with the same hash as the PSK's original cipher suite.
test "processServerHello rejects selected PSK with incompatible cipher suite hash" {
    const psk: [48]u8 = @splat(0x42);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: SessionTicket = .init(0, 0, .aes_256_gcm_sha384, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    var client_out: [2048]u8 = undefined;
    _ = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });

    // The ServerHello repeats the group the client's first flight carried.
    const offers_x25519 = comptime capabilities.supportsGroup(.client, .x25519);
    var p256_key: p256.KeyPair = undefined;
    const key_share: server_hello.KeyShare = if (offers_x25519)
        .{ .x25519 = &server_keypair.public_key.data }
    else blk: {
        const seed: [32]u8 = @splat(0x5b);
        p256_key = try p256.KeyPair.generateDeterministic(.init(seed));
        break :blk .{ .secp256r1 = &p256_key.public_key.data };
    };
    var server_hello_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShareAndPsk(
        &server_hello_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
        0,
    );
    try testing.expectError(error.IllegalParameter, client.processServerHello(sh));
    try testing.expect(!client.core.serverSelectedPsk());
}

// RFC 8446 §4.2.11, §4.4.4 — PSK-offering client rejects a bare Finished when the
// server did not select a PSK (declined-PSK client gets pure-DHE keys and must
// see a full authenticated flight), and still accepts the legitimate PSK
// fast-path when the server does select it. Regression for #73.
test "handleRecord: PSK-offering client rejects bare Finished unless server selected PSK" {
    try skipOutsideDefaultFirstFlight();
    const psk_bytes: [32]u8 = @splat(0x42);
    const identity_bytes = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    // Common setup: client offers a PSK, server has its own ephemeral keypair.
    const client_kp: x25519.KeyPair = try .generate();
    const server_kp: x25519.KeyPair = try .generate();
    const server_ks: server_hello.KeyShare = serverShareForTest(&server_kp);

    var ticket: SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity_bytes);
    ticket.psk.appendSliceAssumeCapacity(&psk_bytes);

    const empty_ee = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    const fake_finished: [4 + 32]u8 = .{ 0x14, 0x00, 0x00, 0x20 } ++ @as([32]u8, @splat(0xaa));

    // ---- Adversarial case: server declines the PSK but tries a bare Finished. ----
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(client_kp),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    client.completeWrite();
    _ = ch_record;

    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
    );
    try client.processServerHello(sh);

    // The server did not select the PSK, but the client offered one.
    try testing.expect(!client.core.serverSelectedPsk());

    // Encrypt EE + bare Finished under the pure DHE handshake key (the server's
    // write key equals the client's rx key when no PSK was selected).
    var server_tx = try client.testPeerLayerFromRx();
    defer server_tx.deinit();
    var no_psk_flight: [64]u8 = undefined;
    @memcpy(no_psk_flight[0..empty_ee.len], &empty_ee);
    @memcpy(no_psk_flight[empty_ee.len .. empty_ee.len + fake_finished.len], &fake_finished);
    var no_psk_record_buf: [1024]u8 = undefined;
    const no_psk_record = try server_tx.encrypt(
        .handshake,
        no_psk_flight[0 .. empty_ee.len + fake_finished.len],
        &no_psk_record_buf,
    );

    var no_psk_mutable: [1024]u8 = undefined;
    @memcpy(no_psk_mutable[0..no_psk_record.len], no_psk_record);
    try testing.expectError(
        error.UnexpectedMessage,
        client.handleRecord(no_psk_mutable[0..no_psk_record.len], &client_out),
    );
    try testing.expect(!client.isConnected());
    try testing.expect(client.state() != .connected);

    // ---- Legitimate case: server selects the PSK and sends a valid bare Finished. ----
    var client2: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try .init(client_kp),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client2.core.policy.insecure_no_chain_anchor = true;
    defer client2.deinit();

    var client2_out: [4096]u8 = undefined;
    const ch2_record = try client2.startWithPsk(&client2_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    client2.completeWrite();
    const ch2 = ch2_record[frame.header_len..];

    var sh2_buf: [256]u8 = undefined;
    const sh2 = try server_hello.encodeWithKeyShareAndPsk(
        &sh2_buf,
        @splat(0xcd),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
        0,
    );
    try client2.processServerHello(sh2);

    try testing.expect(client2.core.serverSelectedPsk());

    // Compute the valid server Finished for the PSK fast path independently.
    var dhe: [x25519.secret_length]u8 = undefined;
    defer crypto.secureZero(u8, &dhe);
    try x25519.sharedSecret(client_kp.secret_key, server_kp.public_key, &dhe);
    const early = hkdf.HkdfSha256.pskEarlySecret(&psk_bytes);
    const hs_secret = hkdf.HkdfSha256.handshakeSecret(early, &dhe);

    var sha_sh: Sha256 = .init(.{});
    sha_sh.update(ch2);
    sha_sh.update(sh2);
    var th_sh: [32]u8 = undefined;
    sha_sh.final(&th_sh);
    const server_secret = hkdf.HkdfSha256.serverHandshakeTrafficSecret(
        hs_secret,
        &hkdf.HkdfSha256.TranscriptHash.init(th_sh),
    );
    const server_fin_key = hkdf.HkdfSha256.finishedKey(server_secret);

    var sha_ee: Sha256 = .init(.{});
    sha_ee.update(ch2);
    sha_ee.update(sh2);
    sha_ee.update(&empty_ee);
    var th_ee: [32]u8 = undefined;
    sha_ee.final(&th_ee);

    var fin_buf: [64]u8 = undefined;
    const fin = try finished.encode(Sha256, &fin_buf, &server_fin_key.data, &th_ee);

    // Encrypt EE + valid Finished under the PSK+DHE handshake key.
    var server_tx2 = try client2.testPeerLayerFromRx();
    defer server_tx2.deinit();
    var psk_flight: [128]u8 = undefined;
    @memcpy(psk_flight[0..empty_ee.len], &empty_ee);
    @memcpy(psk_flight[empty_ee.len .. empty_ee.len + fin.len], fin);
    var psk_record_buf: [1024]u8 = undefined;
    const psk_record = try server_tx2.encrypt(
        .handshake,
        psk_flight[0 .. empty_ee.len + fin.len],
        &psk_record_buf,
    );

    var psk_mutable: [1024]u8 = undefined;
    @memcpy(psk_mutable[0..psk_record.len], psk_record);
    const ev = try client2.handleRecord(psk_mutable[0..psk_record.len], &client2_out);
    try testing.expect(ev == .write);
    try testing.expect(client2.isConnected());
}

// RFC 8446 §4.6.1 — servers may send multiple NewSessionTicket messages;
// their burst accounting must not consume the KeyUpdate flood budget.
test "handleRecord: accepts 17 consecutive NewSessionTickets" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const ticket = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    var wire_buf: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    for (0..17) |_| {
        const record = try server_tx.encrypt(.handshake, &ticket, &wire_buf);
        const ev = try hs.handleRecord(record, &out);
        try testing.expect(ev == .new_session_ticket);
    }
}

// RFC 8446 §4.6.1 — an excessive burst of NewSessionTickets is rejected with
// a ticket-specific error rather than being mislabeled as a KeyUpdate flood.
test "handleRecord: NewSessionTicket flood is rejected with ticket-specific error" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();

    const ticket = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    var wire_buf: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    var count: usize = 0;
    const result = while (count < max_post_handshake_new_session_tickets + 1) : (count += 1) {
        const record = try server_tx.encrypt(.handshake, &ticket, &wire_buf);
        _ = hs.handleRecord(record, &out) catch |err| break err;
    } else error.NoError;
    try testing.expectEqual(error.TooManyNewSessionTickets, result);
}

test "handleRecord: malformed NewSessionTicket is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var next_rx = try hs.core.suite.ratchetServerRx();
    next_rx.inner_limit = hs.rx.inner_limit;
    hs.rx.deinit();
    hs.rx = next_rx;
    var out: [128]u8 = undefined;
    const bad_ticket = [_]u8{ 0x04, 0x00, 0x00, 0x00 };
    var wire_buf: [128]u8 = undefined;
    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    const record = try server_tx.encrypt(.handshake, &bad_ticket, &wire_buf);
    try testing.expectError(error.UnexpectedEof, hs.handleRecord(record, &out));
}

// RFC 8446 §4.6.3 — consecutive KeyUpdates remain independently bounded.
test "handleRecord: KeyUpdate flood is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var out: [64]u8 = undefined;

    // Each iteration sends one KeyUpdate(update_not_requested) record. The
    // server advances its send key after each, in lockstep with our rx ratchet;
    // track the server's secret independently of hs.
    const H = hkdf.HkdfSha256;
    var server_secret = hs.core.suite.sha256.serverAppSecret().*;
    var i: usize = 0;
    const result = while (i < max_post_handshake_key_updates + 1) : (i += 1) {
        var server_tx = try H.makeRecordLayer(.aes_128_gcm_sha256, server_secret);
        defer server_tx.deinit();
        const ku = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x00 };
        var ku_buf: [64]u8 = undefined;
        const ku_wire = try server_tx.encrypt(.handshake, &ku, &ku_buf);
        var rx_buf: [64]u8 = undefined;
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);
        server_secret = H.nextTrafficSecret(server_secret);
        _ = hs.handleRecord(rx_buf[0..ku_wire.len], &out) catch |e| break e;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);
}

// RFC 8446 §5.1 — empty application-data records are valid TLS 1.3 but
// carry no user data. They must not reset the KeyUpdate flood counter;
// otherwise an attacker can interleave empty records to bypass the cap.
test "handleRecord: empty application data does not reset flood counters" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    hs.core.phase.connected.key_update_count = 7;
    hs.core.phase.connected.new_session_ticket_count = 9;

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const app_record = try server_tx.encrypt(.application_data, "", &rec_buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..app_record.len], app_record);
    var out: [64]u8 = undefined;
    const ev = try hs.handleRecord(rx_buf[0..app_record.len], &out);
    try testing.expectEqualSlices(u8, "", ev.application_data);
    try testing.expectEqual(@as(u8, 7), hs.core.phase.connected.key_update_count);
    try testing.expectEqual(@as(u8, 9), hs.core.phase.connected.new_session_ticket_count);
}

// RFC 8446 §4.6.3, §5.1 — the KeyUpdate flood cap must fire even when
// empty application-data records are interleaved between KeyUpdates.
test "handleRecord: KeyUpdate flood cap fires despite empty app-data interleaving" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var out: [64]u8 = undefined;

    const H = hkdf.HkdfSha256;
    var server_secret = hs.core.suite.sha256.serverAppSecret().*;
    var peer_tx = try H.makeRecordLayer(.aes_128_gcm_sha256, server_secret);

    var i: usize = 0;
    const result = while (i < max_post_handshake_key_updates + 1) : (i += 1) {
        const ku = [_]u8{
            @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
            @backingInt(KeyUpdateRequest.update_not_requested),
        };
        var ku_buf: [64]u8 = undefined;
        const ku_wire = try peer_tx.encrypt(.handshake, &ku, &ku_buf);
        var rx_buf: [64]u8 = undefined;
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);

        peer_tx.deinit();
        server_secret = H.nextTrafficSecret(server_secret);

        _ = hs.handleRecord(rx_buf[0..ku_wire.len], &out) catch |e| break e;

        peer_tx = try H.makeRecordLayer(.aes_128_gcm_sha256, server_secret);
        var app_buf: [32]u8 = undefined;
        const app_wire = try peer_tx.encrypt(.application_data, "", &app_buf);
        @memcpy(rx_buf[0..app_wire.len], app_wire);
        _ = hs.handleRecord(rx_buf[0..app_wire.len], &out) catch |e| break e;

        const cloned = try peer_tx.clone();
        peer_tx.deinit();
        peer_tx = cloned;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);
}

// RFC 8446 §5 — the full driver path: pump real wire records through
// handleRecord (plaintext ServerHello, a ChangeCipherSpec to discard, then the
// encrypted flight) and confirm it auto-emits the client Finished as .write and
// reaches connected. The emitted record decrypts to the RFC 8448 §3 client
// Finished.
test "handleRecord: drives RFC 8448 §3 handshake to connected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.core.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);

    var out: [256]u8 = undefined;

    // ServerHello as a plaintext handshake record (header + 90-byte body).
    var sh_record = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x5a } ++ rfc8448_server_hello;
    try testing.expectEqual(Event.none, try hs.handleRecord(&sh_record, &out));
    try testing.expectEqual(.wait_ee, hs.state());

    // Mirror of the client handshake-traffic encryptor (seq 0), captured before
    // the flight completes and swaps tx to the application key.
    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();

    // ChangeCipherSpec — middlebox compat, discarded (RFC 8446 §D.4).
    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectEqual(Event.none, try hs.handleRecord(&ccs, &out));
    try testing.expectEqual(.wait_ee, hs.state());

    // Encrypted server flight: completes the handshake and emits client Finished.
    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight_record.b64", &flight_buf);
    const ev = try hs.handleRecord(flight, &out);
    try testing.expect(hs.isConnected());

    var dec_buf: [128]u8 = undefined;
    @memcpy(dec_buf[0..ev.write.len], ev.write);
    const dec = try peer.decrypt(dec_buf[0..ev.write.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &rfc8448_client_finished, dec.content);
}

// RFC 8446 §2 and §4.4.4 — server application data can precede receipt of client Finished.
// RFC 8448 §3 supplies independent server application keys and handshake records.
test "0.5-RTT: coalesced server data precedes client Finished delivery" {
    const paths: []const enum { record, flight } = &.{ .record, .flight };
    for (paths) |path| {
        var hs = try flightReadyClient();
        defer hs.deinit();
        var server_handshake_rx = try hs.testPeerLayerFromTx();
        defer server_handshake_rx.deinit();
        var server_app: RecordLayer = try .init(
            &.{ .aes_128_gcm_sha256 = .init(.{
                0x9f, 0x02, 0x28, 0x3b, 0x6c, 0x9c, 0x07, 0xef,
                0xc2, 0x6b, 0xb9, 0xf2, 0xac, 0x92, 0xe3, 0x56,
            }) },
            .init(.{ 0xcf, 0x78, 0x2b, 0x88, 0xdd, 0x83, 0x54, 0x9a, 0xad, 0xf1, 0xe9, 0x84 }),
        );
        defer server_app.deinit();
        var transport: [2048]u8 = undefined;
        const flight = rfc8448Fixture("server_flight_record.b64", &transport);
        const plaintext = "server data before client Finished";
        const app = try server_app.encrypt(.application_data, plaintext, transport[flight.len..]);
        const wire_len = flight.len + app.len;
        var client_output: [256]u8 = undefined;
        const pending = switch (path) {
            .record => (try hs.handleRecord(transport[0..flight.len], &client_output)).write,
            .flight => blk: {
                const decrypted = try hs.rx.decrypt(transport[0..flight.len]);
                try hs.processFlight(decrypted.content, hs.core.policy);
                try testing.expectEqual(.send_finished, hs.state());
                break :blk try hs.clientFinished(&client_output);
            },
        };
        try testing.expect(hs.isConnected());
        var saved: [256]u8 = undefined;
        @memcpy(saved[0..pending.len], pending);
        const app_record = transport[flight.len..wire_len];
        if (path == .record) {
            var scratch: [128]u8 = undefined;
            try testing.expectError(error.PendingWrite, hs.handleRecord(app_record, &scratch));
        }
        // The peer has not consumed client Finished. RX must still make progress.
        const result = hs.receiveRecord(app_record);
        const failure: ?ReceiveError = if (result) |_| null else |err| err;
        try testing.expectEqual(@as(?ReceiveError, null), failure);
        const received = try result;
        try testing.expect(received == .application_data);
        try testing.expectEqualStrings(plaintext, received.application_data);
        try testing.expectEqualSlices(u8, saved[0..pending.len], pending);
        // Only now does the peer receive and decrypt client Finished.
        const finished_record = try server_handshake_rx.decrypt(saved[0..pending.len]);
        try testing.expectEqual(.handshake, finished_record.content_type);
        try testing.expectEqualSlices(u8, &rfc8448_client_finished, finished_record.content);
        if (path == .record) hs.completeWrite();
    }
}

// A produced .write must be acknowledged (completeWrite) before the engine
// will accept another call — so a dropped write can't silently desync.
test "handleRecord: unacknowledged write blocks further calls" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var out: [128]u8 = undefined;
    _ = try hs.sendApplicationData("one", &out); // sets pending_write
    try testing.expectError(error.PendingWrite, hs.sendApplicationData("two", &out));
    hs.completeWrite();
    _ = try hs.sendApplicationData("three", &out); // unblocked
}

// RFC 8446 §5.2 — an emitted early-data record consumes the write slot until
// the caller acknowledges it, preventing record-sequence desynchronization.
test "sendEarlyData: unacknowledged write blocks further early data" {
    const psk: [32]u8 = @splat(0x42);
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&.{0x01});
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs: ClientHandshake = .init(try testConfig(try x25519.KeyPair.generate()));
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    _ = try hs.startWithPsk(&out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    hs.completeWrite();

    _ = try hs.sendEarlyData("one", &out);
    try testing.expectError(error.PendingWrite, hs.sendEarlyData("two", &out));
    hs.completeWrite();
    _ = try hs.sendEarlyData("three", &out);
}

// RFC 8446 §5.1 — handshake records cannot carry zero-length fragments.
test "handleRecord: zero-length plaintext handshake is rejected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var rec = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x00 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&rec, &out));
}

// RFC 8446 §5.1 — an encrypted handshake record still must contain a handshake message.
test "handleRecord: zero-length encrypted handshake is rejected" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.handshake, "", &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, hs.handleRecord(wire[0..rec.len], &out));
}

// RFC 8446 §5.4 — all-zero TLSInnerPlaintext has no content type and maps to
// unexpected_message.
test "handleRecord: all-zero inner plaintext maps to unexpected_message" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var server_tx = try hs.testPeerLayerFromRx();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const rec = try encryptAllZeroInnerForTest(&server_tx, 3, &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, hs.handleRecord(wire[0..rec.len], &out));

    var peer = try hs.testPeerLayerFromTx();
    defer peer.deinit();
    const alert_record = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, alert_record, .unexpected_message);
}

// Drive an arbitrary decrypted flight through the state machine from wait_ee.
fn fuzzProcessFlight(_: void, input: []const u8) anyerror!void {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    hs.processServerHello(&rfc8448_server_hello) catch return;
    _ = hs.processFlight(input, hs.core.policy) catch return;
}

test "fuzz: processFlight handles arbitrary decrypted bytes" {
    // Structured seeds exercise the state-machine paths the empty corpus
    // never reaches in the deterministic test build. The EE seed drives
    // wait_ee -> wait_cert_or_cr (the surface where the H4 PSK fast-path
    // auth bypass was found); the bare-Finished seed exercises the fast-path
    // guard; the Cert seed exercises the wait_cert_or_cr certificate arm.
    const empty_ee = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    const bare_finished = [_]u8{ 0x14, 0x00, 0x00, 0x20 } ++ @as([32]u8, @splat(0));
    const empty_cert = [_]u8{ 0x0b, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00 };
    try fuzz_compat.fuzzBytes(fuzzProcessFlight, {}, .{
        .corpus = &.{ &empty_ee, &bare_finished, &empty_cert },
    });
}

// RFC 8446 §4.2.10, §4.4, §4.5 — dedicated 0-RTT client state-machine fuzz
// target. The client offers a PSK ticket that permits early data and only
// advertises X25519 in the key_share, leaving secp256r1 available for a valid
// HelloRetryRequest. The input is treated as a sequence of inbound TLS records
// fed to handleRecord; the target asserts the 0-RTT invariants without panicking.
fn setupZeroRttClientForFuzz(
    ticket: *const SessionTicket,
    alpn_protocols: AlpnProtocols,
) !ClientHandshake {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = .initWithP256(
            rfc8448_client_keypair,
            try p256.KeyPair.generateDeterministic(p256_client_seed),
        ),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .alpn_protocols = alpn_protocols,
    });
    errdefer hs.deinit();

    // Build a ClientHello with PSK + early_data but no P-256 key_share entry,
    // so a HelloRetryRequest selecting secp256r1 is valid (RFC 8446 §4.2.8).
    var ch_buf: [2048]u8 = undefined;
    // Omitting the P-256 share keeps a HelloRetryRequest that selects
    // secp256r1 valid. An approved-only build has no X25519 share, so P-256
    // has to carry the flight there and the HRR scenario does not apply.
    const offers_x25519 = comptime capabilities.supportsGroup(.client, .x25519);
    const p256_share: ?p256.PublicKey = if (offers_x25519)
        null
    else
        hs.core.keypairs.?.p256.public_key;
    const r = try client_hello.encodeWithPsk(&ch_buf, .{
        .random = hs.random,
        .public_key = hs.core.keypairs.?.x25519.public_key,
        .public_key_p256 = p256_share,
        .server_name = hs.core.policy.host_name,
        .alpn_protocols = hs.core.alpn,
    }, .{
        .mode = .psk_dhe_ke,
        .identity = ticket.identity.constSlice(),
        .obfuscated_ticket_age = ticket.ticket_age_add,
        // Binder length for SHA-256 suites, and 0-RTT is offered.
        .binder_len = 32,
        .early_data = .offer,
    });
    const ch = r.msg;

    // Compute the PSK binder over the truncated prefix and patch it in.
    // RFC 8446 §4.2.11.2.
    const H = hkdf.HkdfSha256;
    const early = H.pskEarlySecret(ticket.psk.constSlice());
    const binder_key = H.resumptionBinderKey(early);
    const fin_key = H.finishedKey(.{ .data = binder_key.data });
    var th: H.TranscriptHash = undefined;
    Sha256.hash(ch[0..r.prefix_len], &th.data, .{});
    const binder = H.binder(fin_key, &th);
    @memcpy(ch[r.binder_offset..][0..32], &binder);

    hs.injectClientHello(ch);
    hs.core.phase.wait_server_hello.psk = .{
        .secret = ticket.psk.constSlice(),
        .identity = ticket.identity.constSlice(),
        .obfuscated_ticket_age = ticket.ticket_age_add,
        .cipher_suite = ticket.cipher_suite,
        .kind = .resumption,
        .alpn = ticket.alpn_protocol.constSlice(),
    };
    var slots: [2]level.Output = undefined;
    hs.core.queue = .init(&slots);
    try hs.core.offerEarlyData(ticket.psk.constSlice());
    hs.early_tx = try makeTxRecordLayerLimited(
        ticket.cipher_suite,
        hs.core.earlySecret().?,
        default_inner_limit,
    );
    hs.discardCoreOutputs();

    return hs;
}

fn fuzzZeroRttClient(_: void, input: []const u8) anyerror!void {
    const psk_bytes: [32]u8 = @splat(0x42);
    const identity_bytes = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var ticket: SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 0x4000);
    ticket.identity.appendSliceAssumeCapacity(&identity_bytes);
    ticket.psk.appendSliceAssumeCapacity(&psk_bytes);

    var hs: ClientHandshake = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();

    var out: [4096]u8 = undefined;
    var pos: usize = 0;
    while (pos + frame.header_len <= input.len) {
        const hdr = frame.parseHeader(input[pos..]) catch {
            pos += 1;
            continue;
        };
        const body_len = hdr.length();
        const end = pos + frame.header_len + body_len;
        if (end > input.len or end - pos > max_out_len) {
            pos += 1;
            continue;
        }

        var rec: [max_out_len]u8 = undefined;
        @memcpy(rec[0 .. end - pos], input[pos..end]);

        const ev = hs.handleRecord(rec[0 .. end - pos], &out) catch |err| {
            if (err == error.PendingWrite) hs.completeWrite();
            pos = end;
            continue;
        };
        switch (ev) {
            .write => hs.completeWrite(),
            .key_update => |ku| if (ku.response != null) hs.completeWrite(),
            else => {},
        }
        pos = end;
    }

    // Invariant: HRR invalidates the early-data offer (RFC 8446 §4.1.4).
    if (hs.core.retryGroup() != null) {
        try testing.expect(hs.early_tx == null);
    }
    // Invariant: early data is rejected unless the server signals acceptance
    // in EncryptedExtensions. Once the flight advances past EE, a declined
    // offer must have cleared early_tx. RFC 8446 §4.2.10, §4.5.
    if (!hs.core.earlyDataAccepted() and
        hs.state() != .start and hs.state() != .wait_sh and hs.state() != .wait_ee)
    {
        try testing.expect(hs.early_tx == null);
    }
    // Invariant: a rejected early-data offer must not leave early_tx active
    // once the handshake completes (app-traffic keys are derived from the
    // handshake secret, not the early secret). RFC 8446 §4.2.10, §4.5.
    if (hs.state() == .connected and !hs.core.earlyDataAccepted()) {
        try testing.expect(hs.early_tx == null);
    }
    // Invariant: accepted 0-RTT is not counted as handshake data. After the
    // handshake completes, the early-data RecordLayer must have been closed
    // by sending EndOfEarlyData (which is the only 0-RTT-related message that
    // enters the handshake transcript). The actual early-data bytes are not
    // handshake data and must not be promoted to application traffic.
    // RFC 8446 §4.2.10, §4.5.
    if (hs.core.earlyDataAccepted() and hs.state() == .connected) {
        try testing.expect(hs.early_tx == null);
    }
}

test "fuzz: 0-RTT client state machine handles arbitrary inbound records" {
    // Valid HRR seed: selects secp256r1, which the ClientHello offered in
    // supported_groups but omitted from key_share. This exercises the HRR
    // path where the early-data offer must be invalidated (RFC 8446 §4.1.4).
    var hrr_msg_buf: [128]u8 = undefined;
    const hrr_msg = try server_hello.encodeHelloRetryRequest(
        &hrr_msg_buf,
        &.{},
        .aes_128_gcm_sha256,
        .secp256r1,
    );
    var hrr_record: [128]u8 = undefined;
    const hrr_hdr: frame.Header = .init(.handshake, @intCast(hrr_msg.len));
    hrr_hdr.write(hrr_record[0..frame.header_len]);
    @memcpy(hrr_record[frame.header_len..][0..hrr_msg.len], hrr_msg);
    const hrr_seed = hrr_record[0 .. frame.header_len + hrr_msg.len];

    try fuzz_compat.fuzzBytes(fuzzZeroRttClient, {}, .{
        .corpus = &.{
            &.{},
            hrr_seed,
        },
    });
}

// ----------------------------------------------------------------------------
// HelloRetryRequest client-side tests — RFC 8446 §4.1.4, §4.4.1
// ----------------------------------------------------------------------------

// Helper: encode an HRR handshake message for testing.
fn encodeHrrForTest(
    out: []u8,
    session_id: []const u8,
    suite: CipherSuite,
    group: NamedGroup,
) ![]const u8 {
    return server_hello.encodeHelloRetryRequest(out, session_id, suite, group);
}

const ExtensionInfoForTest = struct {
    offset: usize,
    extensions_len_offset: usize,
};

fn findClientHelloExtensionForTest(msg: []const u8, ext_type: u16) !ExtensionInfoForTest {
    var pos: usize = 4 + 2 + 32;
    const sid_len = msg[pos];
    pos += 1 + sid_len;
    const cipher_suites_len = memx.readInt(u16, msg[pos..][0..2]);
    pos += 2 + cipher_suites_len;
    const compression_methods_len = msg[pos];
    pos += 1 + compression_methods_len;
    const extensions_len_offset = pos;
    const extensions_len = memx.readInt(u16, msg[pos..][0..2]);
    pos += 2;
    const extensions_end = pos + extensions_len;
    while (pos < extensions_end) {
        const found_type = memx.readInt(u16, msg[pos..][0..2]);
        const ext_len = memx.readInt(u16, msg[pos + 2 ..][0..2]);
        if (found_type == ext_type) return .{
            .offset = pos,
            .extensions_len_offset = extensions_len_offset,
        };
        pos += 4 + ext_len;
    }
    return error.MissingExtension;
}

fn removeP256KeyShareForTest(buf: []u8, len: usize) ![]u8 {
    const key_share = try findClientHelloExtensionForTest(buf[0..len], 0x0033);
    const offset = key_share.offset;
    const p256_entry_len = 2 + 2 + p256.public_length;
    const x25519_entry_len = 2 + 2 + x25519.public_length;
    const p256_offset = offset + 4 + 2 + x25519_entry_len;

    @memmove(buf[p256_offset .. len - p256_entry_len], buf[p256_offset + p256_entry_len .. len]);
    const new_len = len - p256_entry_len;

    const body_len = memx.readInt(u24, buf[1..4]);
    memx.writeInt(u24, buf[1..4], body_len - p256_entry_len);
    const extensions_len = memx.readInt(u16, buf[key_share.extensions_len_offset..][0..2]);
    memx.writeInt(
        u16,
        buf[key_share.extensions_len_offset..][0..2],
        extensions_len - p256_entry_len,
    );
    const key_share_ext_len = memx.readInt(u16, buf[offset + 2 ..][0..2]);
    memx.writeInt(u16, buf[offset + 2 ..][0..2], key_share_ext_len - p256_entry_len);
    const shares_len = memx.readInt(u16, buf[offset + 4 ..][0..2]);
    memx.writeInt(u16, buf[offset + 4 ..][0..2], shares_len - p256_entry_len);
    return buf[0..new_len];
}

/// ClientHello1 without the P-256 share, so an HRR selecting secp256r1 is legal.
/// An approved-only build carries P-256 and nothing else, so there is no second
/// group for the HRR to select; the tests that use this skip there.
fn encodeClientHelloMissingP256ShareForTest(out: []u8, hs: *const ClientHandshake) ![]u8 {
    if (comptime !capabilities.supportsGroup(.client, .x25519)) return error.SkipZigTest;
    const full = try client_hello.encode(out, .{
        .random = hs.random,
        .public_key = hs.core.keypairs.?.x25519.public_key,
        .public_key_p256 = hs.core.keypairs.?.p256.public_key,
        .server_name = hs.core.policy.host_name,
        .alpn_protocols = hs.core.alpn,
    });
    return removeP256KeyShareForTest(out, full.len);
}

fn hrrTestKeyPairs() !KeyPairs {
    return .initWithP256(
        rfc8448_client_keypair,
        try p256.KeyPair.generateDeterministic(p256_client_seed),
    );
}

// RFC 8446 §4.2.8 — HRR selected_group must not be a group that already had a
// KeyShareEntry in ClientHello1.
test "processHelloRetryRequest: rejects already-offered key_share group" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = hs.core.keypairs.?.x25519.public_key,
        .public_key_p256 = hs.core.keypairs.?.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    // The first flight carries X25519 by default and P-256 in an approved-only
    // build; either way the selected group is one the client already offered.
    const offers_x25519 = comptime capabilities.supportsGroup(.client, .x25519);
    const offered_group: NamedGroup = if (offers_x25519) .x25519 else .secp256r1;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, offered_group);

    var out: [512]u8 = undefined;
    try testing.expectError(error.IllegalParameter, hs.processHelloRetryRequest(hrr, &out));
}

// RFC 8446 §4.1.4 — a valid HRR for secp256r1 produces ClientHello2 with only
// the secp256r1 key_share.
test "processHelloRetryRequest: secp256r1 selected produces ClientHello2" {
    const client_p256 = try p256.KeyPair.generateDeterministic(p256_client_seed);
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = .initWithP256(rfc8448_client_keypair, client_p256),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(hrr, &out)).?;
    try testing.expectEqual(.wait_sh, hs.state());
    try testing.expectEqual(NamedGroup.secp256r1, hs.core.retryGroup().?);

    const parsed = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expect(parsed.public_key == null);
    try testing.expectEqualSlices(u8, &client_p256.public_key.data, parsed.public_key_p256.?);
}

// RFC 8446 §4.4.1 — the transcript after HRR is:
//   Hash(message_hash || 00 00 Hash.length || Hash(ClientHello1) || HRR || CH2)
// Verify the collapse by computing the expected transcript independently.
test "processHelloRetryRequest: transcript collapse matches §4.4.1" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    // Compute Hash(ClientHello1) independently for comparison.
    var ch1_hash: [32]u8 = undefined;
    Sha256.hash(ch, &ch1_hash, .{});

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(hrr, &out)).?;

    // Independently compute the expected transcript: synthetic || HRR || CH2.
    var expected: Sha256 = .init(.{});
    const synthetic = transcript_util.messageHashSynthetic(32, ch1_hash);
    expected.update(&synthetic);
    expected.update(hrr);
    expected.update(ch2_record[frame.header_len..]);

    const actual = hs.core.suite.sha256.transcript.peek();
    const expected_hash = expected.peek();
    try testing.expectEqualSlices(u8, &expected_hash, &actual);
}

// RFC 8446 §4.1.2 — ClientHello2 may remove a PSK that is incompatible with
// the cipher suite selected by HelloRetryRequest.
test "processHelloRetryRequest: removes PSK with incompatible hash" {
    const group: NamedGroup = .x25519_mlkem768;
    if (!capabilities.supportsHybridGroup(.client, group)) return error.SkipZigTest;

    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &.{group}, .initial_key_share = null },
    });
    defer hs.deinit();
    var ticket: SessionTicket = .init(0, 0, .aes_256_gcm_sha384, null);
    ticket.identity.appendSliceAssumeCapacity(&.{0x01});
    ticket.psk.appendSliceAssumeCapacity(&(@as([48]u8, @splat(0x42))));

    var ch1_out: [4096]u8 = undefined;
    _ = try hs.startWithPsk(&ch1_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    hs.completeWrite();

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, group);
    var ch2_out: [4096]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(hrr, &ch2_out)).?;
    const parsed = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expect(parsed.psk_ext == null);
    try testing.expect(hs.core.phase.wait_server_hello.psk == null);
}

// RFC 8446 §4.1.4 — a second HelloRetryRequest is illegal; the client must
// abort with unexpected_message.
test "processHelloRetryRequest: rejects second HRR" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    _ = try hs.processHelloRetryRequest(hrr, &out);

    // Feed a second HRR — must be rejected.
    try testing.expectError(
        error.UnexpectedMessage,
        hs.processHelloRetryRequest(hrr, &out),
    );
}

// RFC 8446 §4.1.4 — HRR selected_group must be one the client offered.
test "processHelloRetryRequest: rejects unoffered selected_group" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    // secp384r1 is not offered by the client (only X25519 and secp256r1).
    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp384r1);

    var out: [512]u8 = undefined;
    try testing.expectError(
        error.UnsupportedKeyShareGroup,
        hs.processHelloRetryRequest(hrr, &out),
    );
}

// RFC 8446 §4.1.3 — after HRR, the ServerHello cipher suite must match the HRR.
test "processServerHello: post-HRR rejects mismatched cipher suite" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    _ = try hs.processHelloRetryRequest(hrr, &out);

    // ServerHello with a different cipher suite (SHA-384) must be rejected.
    var sh_buf: [192]u8 = undefined;
    const sh = try server_hello.encode(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_256_gcm_sha384,
        .zero,
    );
    try testing.expectError(error.IllegalParameter, hs.processServerHello(sh));
}

// RFC 8446 §4.1.3 — after HRR, the ServerHello key_share group must match the
// HRR selected_group.
test "processServerHello: post-HRR rejects mismatched key_share group" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    // HRR selects secp256r1.
    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    _ = try hs.processHelloRetryRequest(hrr, &out);

    // ServerHello with X25519 key_share (mismatched group) must be rejected.
    var sh_buf: [128]u8 = undefined;
    const sh = try server_hello.encode(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        .init(@splat(0xcd)),
    );
    try testing.expectError(error.IllegalParameter, hs.processServerHello(sh));
}

// RFC 8446 §4.1.3, §4.1.4 — after HRR for secp256r1, the real ServerHello with
// matching cipher suite and secp256r1 key_share is accepted and derives keys.
test "processServerHello: post-HRR accepts matching ServerHello" {
    const server_p256 = try p256.KeyPair.generateDeterministic(p256_server_seed);
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    _ = try hs.processHelloRetryRequest(hrr, &out);

    // Real ServerHello with secp256r1 key_share and the same cipher suite.
    var sh_buf: [192]u8 = undefined;
    // A group the client did not offer: X25519 in an approved-only build,
    // P-256 in the default one.
    const offers_x25519 = comptime capabilities.supportsGroup(.client, .x25519);
    const dummy_x25519: x25519.PublicKey = .init(@splat(0x11));
    const server_ks: server_hello.KeyShare = if (offers_x25519)
        .{ .secp256r1 = &server_p256.public_key.data }
    else
        .{ .x25519 = &dummy_x25519.data };
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
    );
    try hs.processServerHello(sh);
    try testing.expectEqual(.wait_ee, hs.state());
}

// RFC 8446 §4.1.2, §4.1.4, RFC 6066 §3 — ClientHello2 preserves the configured
// SNI when the caller reuses the ClientHello1 output buffer for the retry.
test "handleRecord: HRR preserves SNI when reusing the ClientHello buffer" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = "localhost",
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);
    // Wrap HRR in a plaintext handshake record.
    var hrr_record: [192]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(hrr.len));
    header.write(hrr_record[0..frame.header_len]);
    @memcpy(hrr_record[frame.header_len..][0..hrr.len], hrr);

    const ev = try hs.handleRecord(hrr_record[0 .. frame.header_len + hrr.len], &ch_buf);
    const ch2_record = switch (ev) {
        .write => |bytes| bytes,
        else => {
            try testing.expectEqual(.write, @as(std.meta.Tag(Event), ev));
            unreachable;
        },
    };
    try testing.expectEqual(@as(u8, 0x16), ch2_record[0]);
    const ch2_header = try frame.parseHeader(ch2_record);
    try testing.expectEqual(frame.ContentType.handshake, ch2_header.content_type);
    try testing.expectEqual(ch2_record.len - frame.header_len, ch2_header.length());
    try testing.expectEqual(
        @backingInt(HandshakeType.client_hello),
        ch2_record[frame.header_len],
    );
    try testing.expectEqual(.wait_sh, hs.state());
    try testing.expectEqual(NamedGroup.secp256r1, hs.core.retryGroup().?);
    const parsed = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expectEqualStrings("localhost", parsed.server_name.?);
}

// RFC 8446 §4.1.4 — a normal ServerHello (non-HRR) is not affected by the HRR
// fast-path check. processHelloRetryRequest returns null for non-HRR messages.
test "processHelloRetryRequest: returns null for normal ServerHello" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var out: [512]u8 = undefined;
    const result = try hs.processHelloRetryRequest(&rfc8448_server_hello, &out);
    try testing.expectEqual(@as(?[]const u8, null), result);
    try testing.expectEqual(@as(?NamedGroup, null), hs.core.retryGroup());
}

// RFC 8446 §4.2.2 — HRR with a cookie produces ClientHello2 that echoes the
// cookie verbatim in the cookie extension.
test "processHelloRetryRequest: HRR with cookie echoes cookie in CH2" {
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    // Build an HRR with a cookie by hand: encode a normal HRR then inject a
    // cookie extension into the extensions block.
    var hrr_buf: [256]u8 = undefined;
    const hrr_base = try server_hello.encodeHelloRetryRequest(
        &hrr_buf,
        &.{},
        .aes_128_gcm_sha256,
        .secp256r1,
    );
    // The HRR extensions are: key_share (6 bytes) + supported_versions (6 bytes) = 12.
    // Append a cookie extension (4-byte header + 2-byte cookie_len + cookie bytes).
    const cookie = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const cookie_ext = [_]u8{ 0x00, 0x2c } ++ // cookie extension type
        [_]u8{ 0x00, @intCast(2 + cookie.len) } ++ // extension_data length
        [_]u8{ 0x00, @intCast(cookie.len) } ++ // cookie vector length
        cookie;

    // We need to rewrite the HRR to include the cookie extension. The easiest
    // way is to rebuild it: copy the base HRR, insert the cookie ext before the
    // last 6 bytes (supported_versions), and fix the lengths.
    var hrr_with_cookie: [256]u8 = undefined;
    const base_len = hrr_base.len;
    const cookie_ext_len = cookie_ext.len;
    // The last 6 bytes are supported_versions; insert cookie before them.
    const sv_offset = base_len - 6;
    @memcpy(hrr_with_cookie[0..sv_offset], hrr_base[0..sv_offset]);
    @memcpy(hrr_with_cookie[sv_offset..][0..cookie_ext_len], &cookie_ext);
    @memcpy(hrr_with_cookie[sv_offset + cookie_ext_len ..][0..6], hrr_base[sv_offset..base_len]);
    const new_total = base_len + cookie_ext_len;
    // Fix the handshake body length (bytes 1..4, u24).
    const new_body_len: u24 = @intCast(new_total - 4);
    hrr_with_cookie[1] = @intCast(new_body_len >> 16);
    hrr_with_cookie[2] = @intCast((new_body_len >> 8) & 0xff);
    hrr_with_cookie[3] = @intCast(new_body_len & 0xff);
    // Fix the extensions_len (u16 at offset 42: 4+2+32+1+2+1 = 42).
    const old_ext_len = memx.readInt(u16, hrr_with_cookie[42..][0..2]);
    memx.writeInt(
        u16,
        hrr_with_cookie[42..][0..2],
        old_ext_len + @as(u16, @intCast(cookie_ext_len)),
    );

    var out: [512]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(
        hrr_with_cookie[0..new_total],
        &out,
    )).?;
    try testing.expectEqual(.wait_sh, hs.state());
    const ch2 = ch2_record[frame.header_len..];

    // Verify CH2 contains the cookie extension by searching for the cookie
    // extension type (0x002c) followed by the cookie bytes.
    var found_cookie = false;
    var i: usize = 0;
    while (i + 6 < ch2.len) : (i += 1) {
        if (ch2[i] == 0x00 and ch2[i + 1] == 0x2c) {
            const ext_data_len = memx.readInt(u16, ch2[i + 2 ..][0..2]);
            if (ext_data_len == 2 + cookie.len) {
                const cookie_len = memx.readInt(u16, ch2[i + 4 ..][0..2]);
                if (cookie_len == cookie.len and
                    mem.eql(u8, ch2[i + 6 ..][0..cookie.len], &cookie))
                {
                    found_cookie = true;
                    break;
                }
            }
        }
    }
    try testing.expect(found_cookie);
}

/// Build an HRR with a cookie extension by hand: encode a normal HRR, insert
/// the cookie extension before the trailing supported_versions extension, and
/// fix the enclosing lengths. RFC 8446 §4.1.4, §4.2.2.
fn encodeHrrWithCookieForTest(
    out: []u8,
    suite: CipherSuite,
    group: NamedGroup,
    cookie: []const u8,
) ![]const u8 {
    var base_buf: [128]u8 = undefined;
    const base = try server_hello.encodeHelloRetryRequest(&base_buf, &.{}, suite, group);
    // The HRR extensions are key_share (6 bytes) + supported_versions (6
    // bytes); the cookie extension goes before supported_versions.
    const cookie_ext_len = 4 + 2 + cookie.len;
    const sv_offset = base.len - 6;
    const total = base.len + cookie_ext_len;
    if (out.len < total) return error.BufferTooShort;
    @memcpy(out[0..sv_offset], base[0..sv_offset]);
    memx.writeInt(u16, out[sv_offset..][0..2], 0x002c); // cookie extension
    memx.writeInt(u16, out[sv_offset + 2 ..][0..2], @intCast(2 + cookie.len));
    memx.writeInt(u16, out[sv_offset + 4 ..][0..2], @intCast(cookie.len));
    @memcpy(out[sv_offset + 6 ..][0..cookie.len], cookie);
    @memcpy(out[sv_offset + cookie_ext_len ..][0..6], base[sv_offset..]);
    // Fix the handshake body length (bytes 1..4, u24) and extensions_len
    // (u16 at offset 42: 4+2+32+1+2+1).
    memx.writeInt(u24, out[1..4], @intCast(total - 4));
    const old_ext_len = memx.readInt(u16, out[42..][0..2]);
    memx.writeInt(u16, out[42..][0..2], old_ext_len + @as(u16, @intCast(cookie_ext_len)));
    return out[0..total];
}

// RFC 8446 §4.1.3 — #158: a ServerHello that fails a post-collapse check
// (all-zero X25519 key_share -> IdentityElement) must leave the client in its
// exact pre-message wait_sh state; a following valid ServerHello is processed
// under the original invariants and reaches wait_ee. The pre-fix code left
// the transcript union collapsed, so the second ServerHello read the
// inactive .buffering arm (safe-mode panic, fast-mode UB).
test "processServerHello: failed key exchange rolls back the transcript union" {
    try skipOutsideDefaultFirstFlight();
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = hs.core.keypairs.?.x25519.public_key,
        .public_key_p256 = hs.core.keypairs.?.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    hs.injectClientHello(ch);

    var bad_buf: [256]u8 = undefined;
    // A share for the advertised group with an all-zero key, which fails the
    // key-exchange step rather than the group check.
    const offers_x25519 = comptime capabilities.supportsGroup(.client, .x25519);
    const zero_x25519: x25519.PublicKey = .zero;
    const zero_p256: p256.PublicKey = .init(@splat(0));
    const zero_share: server_hello.KeyShare = if (offers_x25519)
        .{ .x25519 = &zero_x25519.data }
    else
        .{ .secp256r1 = &zero_p256.data };
    const bad_sh = try server_hello.encodeWithKeyShare(
        &bad_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &zero_share,
    );
    try testing.expectError(error.IdentityElement, hs.processServerHello(bad_sh));
    try testing.expectEqual(.wait_sh, hs.state());
    try testing.expect(std.meta.activeTag(hs.core.suite) == .buffering);

    var good_buf: [256]u8 = undefined;
    const server_keypair: x25519.KeyPair = try .generate();
    const good_share: server_hello.KeyShare = serverShareForTest(&server_keypair);
    const good_sh = try server_hello.encodeWithKeyShare(
        &good_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &good_share,
    );
    try hs.processServerHello(good_sh);
    try testing.expectEqual(.wait_ee, hs.state());
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, hs.cipherSuite());
}

// RFC 8446 §4.1.4, §4.2.2 — #158: an HRR whose cookie makes ClientHello2
// exceed the caller's out slice returns BufferTooShort and leaves the client
// in its exact pre-HRR state (suite still buffering, retry_selected_group
// unset); retrying the same HRR with a full-size buffer succeeds and emits a
// valid ClientHello2. The pre-fix code collapsed the transcript union before
// the length check, so the retry read the inactive .buffering arm.
test "processHelloRetryRequest: BufferTooShort rolls back; retry succeeds" {
    const client_p256 = try p256.KeyPair.generateDeterministic(p256_client_seed);
    var hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_leaf_key_storage,
        .keypairs = .initWithP256(rfc8448_client_keypair, client_p256),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    const cookie: [2000]u8 = @splat(0xc0);
    var hrr_buf: [4096]u8 = undefined;
    const hrr = try encodeHrrWithCookieForTest(
        &hrr_buf,
        .aes_128_gcm_sha256,
        .secp256r1,
        &cookie,
    );

    var short_out: [1024]u8 = undefined;
    try testing.expectError(
        error.BufferTooShort,
        hs.processHelloRetryRequest(hrr, &short_out),
    );
    try testing.expectEqual(.wait_sh, hs.state());
    try testing.expect(std.meta.activeTag(hs.core.suite) == .buffering);
    try testing.expectEqual(@as(?NamedGroup, null), hs.core.retryGroup());

    var full_out: [8192]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(hrr, &full_out)).?;
    try testing.expectEqual(.wait_sh, hs.state());
    try testing.expectEqual(NamedGroup.secp256r1, hs.core.retryGroup().?);
    const parsed = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expect(parsed.public_key == null);
    try testing.expectEqualSlices(u8, &client_p256.public_key.data, parsed.public_key_p256.?);
}

// RFC 8446 §4.2.10 — #162: when the server accepts early_data, the negotiated
// cipher suite MUST equal the ticket's (full suite identity, not just the
// HKDF hash). A chacha20_poly1305_sha256 ServerHello against an
// aes_128_gcm_sha256 ticket passes the hash check but must abort with
// illegal_parameter once EncryptedExtensions accepts the early data.
test "EncryptedExtensions: rejects accepted 0-RTT under a different same-hash suite" {
    try skipOutsideDefaultFirstFlight();
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        try x25519.KeyPair.generate(),
        .selected,
        .chacha20_poly1305_sha256,
    );

    try testing.expectError(
        error.IllegalParameter,
        hs.processFlight(&accepted_early_data_ee, hs.core.policy),
    );
    try testing.expect(!hs.core.earlyDataAccepted());
}

// RFC 8446 §4.2.10 — #162: when the server accepts early_data, the selected
// ALPN protocol MUST equal the ALPN of the session that issued the ticket
// (both absent counts as equal; exactly one absent is a mismatch). A server
// whose ALPN preference drifted from h2 to http/1.1 during the ticket
// lifetime must decline early data, not accept it.
test "EncryptedExtensions: rejects accepted 0-RTT under a mismatched ALPN" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.alpn_protocol.appendSliceAssumeCapacity("h2");

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{ "h2", "http/1.1" });
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        try x25519.KeyPair.generate(),
        .selected,
        .aes_128_gcm_sha256,
    );

    // EE: alpn=http/1.1 + early_data.
    const ee_alpn_mismatch = [_]u8{
        0x08, 0x00, 0x00, 0x15, 0x00, 0x13,
        0x00, 0x10, 0x00, 0x0b, 0x00, 0x09,
        0x08, 'h',  't',  't',  'p',  '/',
        '1',  '.',  '1',  0x00, 0x2a, 0x00,
        0x00,
    };
    try testing.expectError(
        error.IllegalParameter,
        hs.processFlight(&ee_alpn_mismatch, hs.core.policy),
    );
    try testing.expect(!hs.core.earlyDataAccepted());
}

// RFC 8446 §4.2.10 — #162: with matching cipher suite and ALPN, accepted
// early_data is reported normally.
test "EncryptedExtensions: accepts 0-RTT when suite and ALPN match the ticket" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.alpn_protocol.appendSliceAssumeCapacity("h2");

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{"h2"});
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        try x25519.KeyPair.generate(),
        .selected,
        .aes_128_gcm_sha256,
    );

    // EE: alpn=h2 + early_data.
    const ee_alpn_match = [_]u8{
        0x08, 0x00, 0x00, 0x0f, 0x00, 0x0d,
        0x00, 0x10, 0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',  0x00, 0x2a, 0x00,
        0x00,
    };
    try hs.processFlight(&ee_alpn_match, hs.core.policy);
    try testing.expect(hs.core.earlyDataAccepted());
    try testing.expectEqualStrings("h2", hs.selectedAlpnProtocol().?);
}

// ---------------------------------------------------------------------------
// EstablishedClientSession extraction (#271)
// ---------------------------------------------------------------------------

/// Test-only helper: a standalone bidirectional layer keyed like an
/// `EstablishedClientSession`'s RX epoch (the peer server's TX key).
fn testPeerLayerFromSessionRx(session: *const EstablishedClientSession) aead.Error!RecordLayer {
    return testMirrorLayer(
        session.suite.suite(),
        session.suite.serverSecretBytes(),
        session.rx.iv,
        session.rx.seq,
        session.rx.inner_limit,
    );
}

/// Test-only helper: a standalone bidirectional layer keyed like an
/// `EstablishedClientSession`'s TX epoch (this client's TX key).
fn testPeerLayerFromSessionTx(session: *const EstablishedClientSession) aead.Error!RecordLayer {
    return testMirrorLayer(
        session.suite.suite(),
        session.suite.clientSecretBytes(),
        session.tx.iv,
        session.tx.seq,
        session.tx.inner_limit,
    );
}

fn expectSameClientEvent(expected: Event, actual: Event) !void {
    try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .application_data => |data| {
            try testing.expectEqualSlices(u8, data, actual.application_data);
        },
        .key_update => |update| {
            try testing.expectEqual(update.rx, actual.key_update.rx);
            try testing.expectEqual(update.tx, actual.key_update.tx);
            if (update.response) |response| {
                try testing.expectEqualSlices(u8, response, actual.key_update.response.?);
            } else try testing.expect(actual.key_update.response == null);
        },
        .new_session_ticket => |ticket| {
            const other = actual.new_session_ticket;
            try testing.expectEqual(ticket.ticket_lifetime, other.ticket_lifetime);
            try testing.expectEqual(ticket.ticket_age_add, other.ticket_age_add);
            try testing.expectEqual(ticket.max_early_data_size, other.max_early_data_size);
            try testing.expectEqualSlices(u8, ticket.ticket_nonce, other.ticket_nonce);
            try testing.expectEqualSlices(u8, ticket.ticket, other.ticket);
        },
        .write, .none, .closed => {},
    }
}

fn expectSameSessionTicket(expected: SessionTicket, actual: SessionTicket) !void {
    try testing.expectEqualSlices(
        u8,
        expected.identity.constSlice(),
        actual.identity.constSlice(),
    );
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
}

// #271 — the client established session must stay compact: a client slot keeps
// one ClientHandshake per worker and one EstablishedClientSession per live
// connection. #281 retains the exporter secret and caller leaf policy: 304 B
// on OpenSSL against ClientHandshake's 1,840 B, with a caller-bound
// post-handshake reassembly slice and skip offset; 1,456 / 3,576 on AWS-LC,
// 1,440 / 3,544 on BoringSSL, and 1,296 / 3,520 on native aarch64
// Review arithmetic derives 1,536 / 3,904 on native x86_64, where crypto's
// AES-GCM key cache is 576 B aligned to 64. Footprint confirmation is pending.
test "EstablishedClientSession: struct stays compact against the handshake engine" {
    const ratio = switch (backend.active) {
        .openssl, .@"openssl-approved" => 5,
        .@"aws-lc", .@"aws-lc-approved", .boringssl => 2,
        .native => 2,
    };
    // The #281 OpenSSL target is <= 304 bytes; other lanes track the inline
    // backend AEAD context sizes.
    const ceiling: usize = switch (backend.active) {
        .openssl, .@"openssl-approved" => 304,
        .@"aws-lc", .@"aws-lc-approved" => 1456,
        .boringssl => 1440,
        .native => if (builtin.cpu.arch == .x86_64) 1648 else 1296,
    };
    comptime {
        assert(@sizeOf(EstablishedClientSession) * ratio < @sizeOf(ClientHandshake));
        assert(@sizeOf(EstablishedClientSession) <= ceiling);
    }
}

// RFC 8446 §4.6.3, §5.1, §6.1 — the extracted client session runs the same
// connected code paths as the handshake engine. connectedTestClient is
// deterministic (RFC 8448 fixture), so one scripted record sequence drives a
// kept-connected control engine and an extracted session in parallel; every
// event — including the KeyUpdate response record bytes, which pin the TX key
// and sequence continuity — must match exactly.
test "extractEstablished: connected events match the handshake engine" {
    var control = try connectedTestClient();
    defer control.deinit();
    var source = try connectedTestClient();
    var peer_tx = try source.testPeerLayerFromRx();
    defer peer_tx.deinit();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();

    var wire_buf: [128]u8 = undefined;
    var control_rx: [128]u8 = undefined;
    var session_rx: [128]u8 = undefined;
    var control_out: [128]u8 = undefined;
    var session_out: [128]u8 = undefined;

    // Inbound application data classifies identically.
    const app_wire = try peer_tx.encrypt(.application_data, "ping", &wire_buf);
    @memcpy(control_rx[0..app_wire.len], app_wire);
    const control_ev = try control.handleRecord(control_rx[0..app_wire.len], &control_out);
    @memcpy(session_rx[0..app_wire.len], app_wire);
    const session_ev = try session.handle(session_rx[0..app_wire.len], &session_out);
    try expectSameClientEvent(control_ev, session_ev);

    // An update_requested KeyUpdate ratchets RX and elicits the same response
    // record under the same old TX key and sequence (§4.6.3).
    const ku_requested = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const ku_wire = try peer_tx.encrypt(.handshake, &ku_requested, &wire_buf);
    @memcpy(control_rx[0..ku_wire.len], ku_wire);
    const control_ku = try control.handleRecord(control_rx[0..ku_wire.len], &control_out);
    @memcpy(session_rx[0..ku_wire.len], ku_wire);
    const session_ku = try session.handle(session_rx[0..ku_wire.len], &session_out);
    try expectSameClientEvent(control_ku, session_ku);
    try testing.expect(session.hasPendingWrite());
    try testing.expect(!session.hasPendingKeyUpdateResponse());
    control.completeWrite();
    session.completeWrite();

    // Both ratcheted epochs stay aligned: the next server record decrypts on
    // both engines.
    peer_tx.deinit();
    peer_tx = try testPeerLayerFromSessionRx(&session);
    const after_wire = try peer_tx.encrypt(.application_data, "after", &wire_buf);
    @memcpy(control_rx[0..after_wire.len], after_wire);
    const control_after = try control.handleRecord(control_rx[0..after_wire.len], &control_out);
    @memcpy(session_rx[0..after_wire.len], after_wire);
    const session_after = try session.handle(session_rx[0..after_wire.len], &session_out);
    try expectSameClientEvent(control_after, session_after);

    // update_not_requested ratchets RX without a TX response or epoch change.
    const ku_not_requested = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    const ku_nr_wire = try peer_tx.encrypt(.handshake, &ku_not_requested, &wire_buf);
    @memcpy(control_rx[0..ku_nr_wire.len], ku_nr_wire);
    const control_nr = try control.handleRecord(control_rx[0..ku_nr_wire.len], &control_out);
    @memcpy(session_rx[0..ku_nr_wire.len], ku_nr_wire);
    const session_nr = try session.handle(session_rx[0..ku_nr_wire.len], &session_out);
    try expectSameClientEvent(control_nr, session_nr);
    try testing.expect(!session.hasPendingWrite());
    try testing.expectEqual(@as(u64, 0), session.rx.seq);

    // A post-handshake NewSessionTicket surfaces the same fields from both.
    peer_tx.deinit();
    peer_tx = try testPeerLayerFromSessionRx(&session);
    const ticket_msg = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    const ticket_wire = try peer_tx.encrypt(.handshake, &ticket_msg, &wire_buf);
    @memcpy(control_rx[0..ticket_wire.len], ticket_wire);
    const control_ticket = try control.handleRecord(control_rx[0..ticket_wire.len], &control_out);
    @memcpy(session_rx[0..ticket_wire.len], ticket_wire);
    const session_ticket = try session.handle(session_rx[0..ticket_wire.len], &session_out);
    try expectSameClientEvent(control_ticket, session_ticket);

    // close_notify closes both cleanly (§6.1) and records neither as an alert.
    const close_notify = [_]u8{ 0x01, 0x00 };
    const close_wire = try peer_tx.encrypt(.alert, &close_notify, &wire_buf);
    @memcpy(control_rx[0..close_wire.len], close_wire);
    const control_close = try control.handleRecord(control_rx[0..close_wire.len], &control_out);
    @memcpy(session_rx[0..close_wire.len], close_wire);
    const session_close = try session.handle(session_rx[0..close_wire.len], &session_out);
    try expectSameClientEvent(control_close, session_close);
    try testing.expect(control.lastPeerAlert() == null);
    try testing.expect(session.lastPeerAlert() == null);
}

// RFC 8446 §4.6.3 — the extracted session owns the traffic record layers and
// their backend contexts; the pooled handshake engine can be deinit'd
// immediately without double-freeing them, and the session stays fully live.
test "extractEstablished: engine is consumed and immediate deinit is safe" {
    var source = try connectedTestClient();
    try testing.expect(source.isConnected());
    try testing.expectEqual(.connected, source.state());
    var session = source.extractEstablished();
    defer session.deinit();
    try testing.expect(!source.isConnected());
    try testing.expectEqual(.extracted, source.state());
    try testing.expectEqual(@as(?NamedGroup, .x25519), source.negotiatedGroup());
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, session.cipherSuite());
    try testing.expectEqual(NamedGroup.x25519, session.negotiatedGroup());
    try testing.expect(!session.isResumed());
    source.deinit();

    var peer_tx = try testPeerLayerFromSessionRx(&session);
    defer peer_tx.deinit();
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const app_wire = try peer_tx.encrypt(.application_data, "live", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "live", ev.application_data);

    var out: [64]u8 = undefined;
    _ = try session.sendApplicationData("ack", &out);
    try testing.expect(session.hasPendingWrite());
    session.completeWrite();
}

// #81/#115/#271 — extraction wipes the record-layer bytes and handshake suite
// left behind in the consumed client engine immediately, without freeing the
// moved contexts: on the inline-context backends (AWS-LC, BoringSSL) those
// bytes are the live traffic keys, and on OpenSSL they are the key/IV
// duplicates plus stale context pointers. The session's moved copies stay
// live. The all-zero assertion is exact so it also fails under Debug
// `= undefined` poison and under fast mode where `= undefined` is a no-op.
test "extractEstablished: moved-from rx/tx and suite are wiped, the session's copies stay live" {
    var source = try connectedTestClient();
    var peer_tx = try source.testPeerLayerFromRx();
    defer peer_tx.deinit();
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&source.rx), 0));
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&source.tx), 0));

    var session = source.extractEstablished();
    defer session.deinit();

    try testing.expect(mem.allEqual(u8, mem.asBytes(&source.rx), 0));
    try testing.expect(mem.allEqual(u8, mem.asBytes(&source.tx), 0));
    switch (source.core.suite) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*arm| {
            try testing.expect(mem.allEqual(u8, mem.asBytes(arm), 0));
        },
    }
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&session.rx), 0));
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&session.tx), 0));
    try testing.expect(!mem.allEqual(u8, session.suite.clientSecretBytes(), 0));
    try testing.expect(!mem.allEqual(u8, session.suite.serverSecretBytes(), 0));
    source.deinit();

    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const app_wire = try peer_tx.encrypt(.application_data, "live", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "live", ev.application_data);
}

// RFC 8446 §4.6.1, §4.6.3 — the flood budget counters move into the extracted
// session, and non-empty application data resets both; empty records do not.
test "extractEstablished: flood caps survive extraction and reset on app data" {
    var source = try connectedTestClient();
    source.core.phase.connected.key_update_count = max_post_handshake_key_updates - 1;
    source.core.phase.connected.new_session_ticket_count =
        max_post_handshake_new_session_tickets - 1;
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();
    try testing.expectEqual(
        @as(u8, max_post_handshake_key_updates - 1),
        session.key_update_count,
    );
    try testing.expectEqual(
        @as(u8, max_post_handshake_new_session_tickets - 1),
        session.new_session_ticket_count,
    );

    const ticket = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var wire_buf: [128]u8 = undefined;
    var rx_buf: [128]u8 = undefined;

    // The last allowed ticket before the cap is accepted...
    var peer_tx = try testPeerLayerFromSessionRx(&session);
    defer peer_tx.deinit();
    const ticket_wire = try peer_tx.encrypt(.handshake, &ticket, &wire_buf);
    @memcpy(rx_buf[0..ticket_wire.len], ticket_wire);
    const ticket_ev = try session.receive(rx_buf[0..ticket_wire.len]);
    try testing.expectEqualSlices(u8, &.{0xbb}, ticket_ev.new_session_ticket.ticket);
    try testing.expectEqual(
        @as(u8, max_post_handshake_new_session_tickets),
        session.new_session_ticket_count,
    );

    // ...and one more is a ticket flood, independent of the KeyUpdate cap.
    peer_tx.deinit();
    peer_tx = try testPeerLayerFromSessionRx(&session);
    const rx_seq_before = session.rx.seq;
    const flood_wire = try peer_tx.encrypt(.handshake, &ticket, &wire_buf);
    @memcpy(rx_buf[0..flood_wire.len], flood_wire);
    try testing.expectError(
        error.TooManyNewSessionTickets,
        session.receive(rx_buf[0..flood_wire.len]),
    );
    try testing.expectEqual(rx_seq_before, session.rx.seq);
    try testing.expectEqual(
        @as(u8, max_post_handshake_new_session_tickets),
        session.new_session_ticket_count,
    );

    // Non-empty application data resets both burst budgets.
    peer_tx.deinit();
    peer_tx = try testPeerLayerFromSessionRx(&session);
    const app_wire = try peer_tx.encrypt(.application_data, "reset", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const app_ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "reset", app_ev.application_data);
    try testing.expectEqual(@as(u8, 0), session.key_update_count);
    try testing.expectEqual(@as(u8, 0), session.new_session_ticket_count);

    // The cap is live again: the remaining KeyUpdate budget is exhausted by
    // consecutive update_not_requested records, then refused.
    var i: u8 = 0;
    while (i < max_post_handshake_key_updates) : (i += 1) {
        peer_tx.deinit();
        peer_tx = try testPeerLayerFromSessionRx(&session);
        const ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);
        const ev = try session.receive(rx_buf[0..ku_wire.len]);
        try testing.expectEqual(KeyUpdateRequest.update_not_requested, ev.key_update);
    }
    peer_tx.deinit();
    peer_tx = try testPeerLayerFromSessionRx(&session);
    const last_ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..last_ku_wire.len], last_ku_wire);
    try testing.expectError(error.TooManyKeyUpdates, session.receive(rx_buf[0..last_ku_wire.len]));
    try testing.expectEqual(@as(u8, max_post_handshake_key_updates), session.key_update_count);

    // A non-empty application-data record clears the KeyUpdate cap too.
    peer_tx.deinit();
    peer_tx = try testPeerLayerFromSessionRx(&session);
    const reset_wire = try peer_tx.encrypt(.application_data, "again", &wire_buf);
    @memcpy(rx_buf[0..reset_wire.len], reset_wire);
    const reset_ev = try session.receive(rx_buf[0..reset_wire.len]);
    try testing.expectEqualSlices(u8, "again", reset_ev.application_data);
    try testing.expectEqual(@as(u8, 0), session.key_update_count);
    peer_tx.deinit();
    peer_tx = try testPeerLayerFromSessionRx(&session);
    const accepted_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..accepted_wire.len], accepted_wire);
    const accepted = try session.receive(rx_buf[0..accepted_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_not_requested, accepted.key_update);
}

// RFC 8446 §5.1, §5.2, §6.2 — the extracted session keeps the client's
// application-data fast path and transactional rollback: decryption and
// post-handshake errors leave rx.seq unchanged, and fatal alerts still record
// lastPeerAlert().
test "extractEstablished: rollback and alerts match the handshake engine" {
    var source = try connectedTestClient();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();

    var server_tx = try testPeerLayerFromSessionRx(&session);
    defer server_tx.deinit();
    try testing.expect(session.lastPeerAlert() == null);

    // Empty application data advances rx.seq without resetting flood counters.
    session.key_update_count = 3;
    session.new_session_ticket_count = 4;
    var wire_buf: [128]u8 = undefined;
    var rec: [128]u8 = undefined;
    const empty_app = try server_tx.encrypt(.application_data, "", &wire_buf);
    @memcpy(rec[0..empty_app.len], empty_app);
    const empty_ev = try session.receive(rec[0..empty_app.len]);
    try testing.expectEqual(@as(usize, 0), empty_ev.application_data.len);
    try testing.expectEqual(@as(u64, 1), session.rx.seq);
    try testing.expectEqual(@as(u8, 3), session.key_update_count);
    try testing.expectEqual(@as(u8, 4), session.new_session_ticket_count);

    // Non-empty application data advances rx.seq and resets flood counters.
    const app = try server_tx.encrypt(.application_data, "ok", &wire_buf);
    @memcpy(rec[0..app.len], app);
    const app_ev = try session.receive(rec[0..app.len]);
    try testing.expectEqualStrings("ok", app_ev.application_data);
    try testing.expectEqual(@as(u64, 2), session.rx.seq);
    try testing.expectEqual(@as(u8, 0), session.key_update_count);
    try testing.expectEqual(@as(u8, 0), session.new_session_ticket_count);

    // Corrupted tag fails AuthenticationFailed and keeps rx.seq unchanged.
    var bad_tx = try testPeerLayerFromSessionRx(&session);
    defer bad_tx.deinit();
    const bad_app = try bad_tx.encrypt(.application_data, "bad", &wire_buf);
    @memcpy(rec[0..bad_app.len], bad_app);
    rec[bad_app.len - 1] ^= 0xff;
    try testing.expectError(error.AuthenticationFailed, session.receive(rec[0..bad_app.len]));
    try testing.expectEqual(@as(u64, 2), session.rx.seq);

    // All-zero inner plaintext fails decryptProtected after seq++ and rolls back rx.seq.
    var zero_tx = try testPeerLayerFromSessionRx(&session);
    defer zero_tx.deinit();
    const zero_inner = try zero_tx.encrypt(@fromBackingInt(0), "", &wire_buf);
    @memcpy(rec[0..zero_inner.len], zero_inner);
    try testing.expectError(error.UnexpectedMessage, session.receive(rec[0..zero_inner.len]));
    try testing.expectEqual(@as(u64, 2), session.rx.seq);

    // Empty handshake fragment fails on the cold control path and rolls back rx.seq.
    var empty_hs_tx = try testPeerLayerFromSessionRx(&session);
    defer empty_hs_tx.deinit();
    const empty_hs = try empty_hs_tx.encrypt(.handshake, "", &wire_buf);
    @memcpy(rec[0..empty_hs.len], empty_hs);
    try testing.expectError(error.UnexpectedMessage, session.receive(rec[0..empty_hs.len]));
    try testing.expectEqual(@as(u64, 2), session.rx.seq);

    // Fatal alert records lastPeerAlert and rolls back rx.seq.
    var alert_tx = try testPeerLayerFromSessionRx(&session);
    defer alert_tx.deinit();
    const fatal_body = [_]u8{
        @backingInt(alert.Level.fatal),
        @backingInt(alert.Description.internal_error),
    };
    const fatal_rec = try alert_tx.encrypt(.alert, &fatal_body, &wire_buf);
    @memcpy(rec[0..fatal_rec.len], fatal_rec);
    try testing.expectError(error.PeerAlert, session.receive(rec[0..fatal_rec.len]));
    try testing.expectEqual(@as(u64, 2), session.rx.seq);
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .internal_error }),
        session.lastPeerAlert(),
    );

    // close_notify is a clean close, never replaces the recorded alert (§6.1),
    // and advances rx.seq normally.
    var close_tx = try testPeerLayerFromSessionRx(&session);
    defer close_tx.deinit();
    const close_notify = [_]u8{ 0x01, 0x00 };
    const close_rec = try close_tx.encrypt(.alert, &close_notify, &wire_buf);
    @memcpy(rec[0..close_rec.len], close_rec);
    try testing.expectEqual(ReceiveEvent.closed, try session.receive(rec[0..close_rec.len]));
    try testing.expectEqual(@as(u64, 3), session.rx.seq);
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .internal_error }),
        session.lastPeerAlert(),
    );
}

// RFC 8446 §4.6.3 — receive() defers the update_requested response: the
// obligation lives in the extracted session and blocks application writes
// until the caller serializes its own response.
test "extractEstablished: deferred KeyUpdate obligation blocks application writes" {
    var source = try connectedTestClient();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();

    var peer_tx = try testPeerLayerFromSessionRx(&session);
    defer peer_tx.deinit();
    var peer_rx = try testPeerLayerFromSessionTx(&session);
    defer peer_rx.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var wire_buf: [64]u8 = undefined;
    const ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ev = try session.receive(rx_buf[0..ku_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, ev.key_update);
    try testing.expect(session.hasPendingKeyUpdateResponse());

    var out: [64]u8 = undefined;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        session.sendApplicationData("blocked", &out),
    );
    const response = try session.sendKeyUpdate(&out, .update_not_requested);
    try testing.expect(session.hasPendingWrite());
    try testing.expect(!session.hasPendingKeyUpdateResponse());
    // The response encrypted under the old TX key with the old sequence.
    @memcpy(rx_buf[0..response.len], response);
    const dec = try peer_rx.decrypt(rx_buf[0..response.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x18, 0x00, 0x00, 0x01, 0x00 }, dec.content);
    session.completeWrite();
    _ = try session.sendApplicationData("resumed", &out);
    session.completeWrite();
}

// RFC 8446 §4.6.3, §5.2, §7.2 — handle() on an update_requested KeyUpdate is
// transactional: a short output fails before the ratchet, response obligation,
// or TX latch commits, the staged RX context is released, and the original
// unratcheted epoch still decrypts.
test "extractEstablished: short out rolls back a requested KeyUpdate" {
    var source = try connectedTestClient();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var wire_buf: [64]u8 = undefined;
    var ku_buf: [64]u8 = undefined;
    var ku_len: usize = 0;
    {
        var peer_tx = try testPeerLayerFromSessionRx(&session);
        defer peer_tx.deinit();
        const ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
        ku_len = ku_wire.len;
        @memcpy(ku_buf[0..ku_len], ku_wire);
    }

    // Shorter than the fixed header alone, so the KeyUpdate response cannot
    // fit after RX has already ratcheted inside the staged engine.
    var short_out: [frame.header_len]u8 = undefined;
    try testing.expectError(
        error.BufferTooShort,
        session.handle(ku_buf[0..ku_len], &short_out),
    );
    try testing.expectEqual(@as(u64, 0), session.rx.seq);
    try testing.expect(!session.hasPendingKeyUpdateResponse());
    try testing.expect(!session.hasPendingWrite());

    // The original RX context and epoch are intact: a fresh record at the
    // unratcheted sequence number still decrypts.
    var peer_tx = try testPeerLayerFromSessionRx(&session);
    defer peer_tx.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try peer_tx.encrypt(.application_data, "still epoch zero", &wire_buf);
    @memcpy(app_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(app_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "still epoch zero", ev.application_data);
    try testing.expectEqual(@as(u64, 1), session.rx.seq);
}

// RFC 8446 §4.6.1 — a NewSessionTicket accepted by the extracted session
// derives a SessionTicket byte-for-byte identical to the non-extracted
// ClientHandshake's.
test "extractEstablished: NewSessionTicket derives the same ticket as the handshake engine" {
    var control = try connectedTestClient();
    defer control.deinit();
    var source = try connectedTestClient();
    var peer_tx = try source.testPeerLayerFromRx();
    defer peer_tx.deinit();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();

    const ticket_msg = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    var wire_buf: [128]u8 = undefined;
    const record = try peer_tx.encrypt(.handshake, &ticket_msg, &wire_buf);
    var control_rx: [128]u8 = undefined;
    var session_rx: [128]u8 = undefined;
    var control_out: [128]u8 = undefined;
    var session_out: [128]u8 = undefined;
    @memcpy(control_rx[0..record.len], record);
    @memcpy(session_rx[0..record.len], record);
    const control_ev = try control.handleRecord(control_rx[0..record.len], &control_out);
    const session_ev = try session.handle(session_rx[0..record.len], &session_out);
    try expectSameClientEvent(control_ev, session_ev);

    var expected = try control.deriveSessionTicket(control_ev.new_session_ticket);
    defer expected.secureZero();
    var actual = try session.deriveSessionTicket(
        session_ev.new_session_ticket,
        null,
        null,
    );
    defer actual.secureZero();
    try expectSameSessionTicket(expected, actual);
    try testing.expectEqual(@as(usize, 32), actual.psk.len);

    // The explicit metadata parameters fill the same fields the handshake
    // engine copies from its own policy and selected ALPN.
    var bound = try session.deriveSessionTicket(
        session_ev.new_session_ticket,
        "ztls.server.test",
        "h2",
    );
    defer bound.secureZero();
    try testing.expectEqualStrings("ztls.server.test", bound.server_name.constSlice());
    try testing.expectEqualStrings("h2", bound.alpn_protocol.constSlice());
    try testing.expectEqualSlices(u8, actual.psk.constSlice(), bound.psk.constSlice());
}

// RFC 8446 §4.6.3 — the session's own TX paths: alert emission rides the
// pending-write latch, sendKeyUpdate ratchets TX while encrypting under the old
// key, and ratchetTx advances the epoch after an externally sent KeyUpdate.
test "extractEstablished: sendAlert latches and key updates advance the TX epoch" {
    var source = try connectedTestClient();
    var peer_rx = try source.testPeerLayerFromTx();
    defer peer_rx.deinit();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();

    var out: [128]u8 = undefined;
    var rec_buf: [128]u8 = undefined;
    const alert_record = try session.sendAlert(.close_notify, &out);
    try testing.expect(session.hasPendingWrite());
    try testing.expectError(error.PendingWrite, session.sendAlert(.close_notify, &out));
    try testing.expectError(error.PendingWrite, session.ratchetTx(.update_not_requested));
    @memcpy(rec_buf[0..alert_record.len], alert_record);
    const dec = try peer_rx.decrypt(rec_buf[0..alert_record.len]);
    try testing.expectEqual(.alert, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x00 }, dec.content);
    session.completeWrite();

    // A self-initiated KeyUpdate encrypts under the old key, then ratchets TX.
    const ku_record = try session.sendKeyUpdate(&out, .update_requested);
    try testing.expect(session.hasPendingWrite());
    @memcpy(rec_buf[0..ku_record.len], ku_record);
    const dec_ku = try peer_rx.decrypt(rec_buf[0..ku_record.len]);
    try testing.expectEqual(.handshake, dec_ku.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x18, 0x00, 0x00, 0x01, 0x01 }, dec_ku.content);
    session.completeWrite();

    var peer_rx_next = try testPeerLayerFromSessionTx(&session);
    defer peer_rx_next.deinit();
    const app_record = try session.sendApplicationData("next epoch", &out);
    session.completeWrite();
    @memcpy(rec_buf[0..app_record.len], app_record);
    try testing.expectError(
        error.AuthenticationFailed,
        peer_rx.decrypt(rec_buf[0..app_record.len]),
    );
    @memcpy(rec_buf[0..app_record.len], app_record);
    const dec_next = try peer_rx_next.decrypt(rec_buf[0..app_record.len]);
    try testing.expectEqualSlices(u8, "next epoch", dec_next.content);

    // ratchetTx after an externally sent KeyUpdate: the next record is under
    // the new epoch — undecryptable by the old peer key, decryptable by a
    // fresh clone taken before the send (§4.6.3, §5.3).
    try session.ratchetTx(.update_requested);
    peer_rx_next.deinit();
    peer_rx_next = try testPeerLayerFromSessionTx(&session);
    const external_record = try session.sendApplicationData("externally ratcheted", &out);
    session.completeWrite();
    @memcpy(rec_buf[0..external_record.len], external_record);
    const dec_external = try peer_rx_next.decrypt(rec_buf[0..external_record.len]);
    try testing.expectEqualSlices(u8, "externally ratcheted", dec_external.content);
}

// RFC 8446 §4.2.11 — whether the completed handshake resumed via a session
// ticket PSK versus an external PSK carries through extraction.
test "extractEstablished: resumed state follows psk_kind" {
    var source = try connectedTestClient();
    source.core.phase.connected.psk_kind = .resumption;
    var resumed = source.extractEstablished();
    defer resumed.deinit();
    source.deinit();
    try testing.expect(resumed.isResumed());

    var source_external = try connectedTestClient();
    source_external.core.phase.connected.psk_kind = .external;
    var external = source_external.extractEstablished();
    defer external.deinit();
    source_external.deinit();
    try testing.expect(!external.isResumed());
}

// RFC 8446 §4.6.1 — deriveSessionTicket stores the configured reference
// identity, not the SNI value, so address-literal tickets remain bound.
test "deriveSessionTicket: stores the full reference identity for literal hosts" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    hs.core.policy.host_name = "127.0.0.1";
    const nst: NewSessionTicket = .{
        .ticket_lifetime = 60,
        .ticket_age_add = 7,
        .ticket_nonce = &.{0x00},
        .ticket = "ticket-literal",
    };
    const ticket = try hs.deriveSessionTicket(nst);
    try testing.expectEqualStrings("127.0.0.1", ticket.server_name.constSlice());
}

// W1 regression — a connected client's reader task and writer task run
// concurrently. Post-handshake control processing must never copy a stale TX
// sequence or pending_write/latch back into the engine. Ticket records keep
// arriving while the writer sends constant plaintext; every writer iteration
// asserts tx.seq advances by exactly one and never rewinds (no nonce reuse).
const SplitRaceState = struct {
    started: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
};

fn splitRaceReceive(session: anytype, record: []u8) !void {
    if (comptime @hasDecl(@TypeOf(session.*), "receiveRecord")) {
        _ = try session.receiveRecord(record);
    } else {
        _ = try session.receive(record);
    }
}

fn splitRaceReader(
    comptime Session: type,
    session: *Session,
    peer_tx: *RecordLayer,
    race_state: *SplitRaceState,
) void {
    var ticket_buf: [64]u8 = undefined;
    const ticket_msg = NewSessionTicket.encode(&ticket_buf, .{
        .ticket_lifetime = 60,
        .ticket_age_add = 1,
        .ticket_nonce = &.{0},
        .ticket = "race-ticket",
    }) catch {
        race_state.failed.store(true, .release);
        race_state.started.store(true, .release);
        return;
    };
    race_state.started.store(true, .release);
    var wire_buf: [128]u8 = undefined;
    var record_buf: [128]u8 = undefined;
    var iteration: usize = 0;
    while (!race_state.done.load(.acquire)) : (iteration += 1) {
        // Interleave application data so neither post-handshake flood cap trips.
        if (iteration % 8 == 0) {
            const record = peer_tx.encrypt(.application_data, "r", &wire_buf) catch {
                race_state.failed.store(true, .release);
                return;
            };
            @memcpy(record_buf[0..record.len], record);
            splitRaceReceive(session, record_buf[0..record.len]) catch {
                race_state.failed.store(true, .release);
                return;
            };
        } else {
            const record = peer_tx.encrypt(.handshake, ticket_msg, &wire_buf) catch {
                race_state.failed.store(true, .release);
                return;
            };
            @memcpy(record_buf[0..record.len], record);
            splitRaceReceive(session, record_buf[0..record.len]) catch {
                race_state.failed.store(true, .release);
                return;
            };
        }
    }
}

fn splitRaceHandshakeReader(
    hs: *ClientHandshake,
    peer_tx: *RecordLayer,
    race_state: *SplitRaceState,
) void {
    splitRaceReader(ClientHandshake, hs, peer_tx, race_state);
}

fn splitRaceSessionReader(
    s: *EstablishedClientSession,
    peer_tx: *RecordLayer,
    race_state: *SplitRaceState,
) void {
    splitRaceReader(EstablishedClientSession, s, peer_tx, race_state);
}

fn splitRaceWrites(
    comptime Session: type,
    session: *Session,
    peer_tx: *RecordLayer,
    race_state: *SplitRaceState,
) !void {
    const reader_thread: std.Thread = try .spawn(.{}, if (Session == ClientHandshake)
        splitRaceHandshakeReader
    else
        splitRaceSessionReader, .{ session, peer_tx, race_state });
    while (!race_state.started.load(.acquire)) {
        std.Thread.yield() catch return error.TestGateTimedOut;
    }
    var out: [128]u8 = undefined;
    var expected_seq = session.tx.seq;
    const writes: usize = 20_000;
    var actual_writes: usize = 0;
    while (actual_writes < writes) : (actual_writes += 1) {
        if (session.tx.seq != expected_seq) {
            race_state.failed.store(true, .release);
            break;
        }
        _ = session.sendApplicationData("constant-payload", &out) catch {
            race_state.failed.store(true, .release);
            break;
        };
        session.completeWrite();
        expected_seq += 1;
        if (session.tx.seq != expected_seq) {
            race_state.failed.store(true, .release);
            break;
        }
    }
    race_state.done.store(true, .release);
    reader_thread.join();
    if (race_state.failed.load(.acquire)) return error.TestRaceDetected;
    try testing.expectEqual(writes, actual_writes);
    try testing.expectEqual(@as(u64, writes), session.tx.seq);
}

test "threaded: ClientHandshake reader cannot rewind writer tx.seq" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var peer_tx = try hs.testPeerLayerFromRx();
    defer peer_tx.deinit();
    var race_state: SplitRaceState = .{};
    try splitRaceWrites(ClientHandshake, &hs, &peer_tx, &race_state);
}

test "threaded: EstablishedClientSession reader cannot rewind writer tx.seq" {
    var source = try connectedTestClient();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();
    var peer_tx = try testPeerLayerFromSessionRx(&session);
    defer peer_tx.deinit();
    var race_state: SplitRaceState = .{};
    try splitRaceWrites(EstablishedClientSession, &session, &peer_tx, &race_state);
}
