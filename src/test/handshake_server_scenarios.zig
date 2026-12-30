//! Black-box server scenarios over the public record-engine API.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const print = std.debug.print;
const mem = std.mem;
const testing = std.testing;
const builtin = @import("builtin");

const backend = @import("crypto");
const Sha256 = backend.sha2.Sha256;
const Sha384 = backend.sha2.Sha384;
const stdx = @import("stdx");
const buffer = stdx.buffer;

const aead = @import("../aead.zig");
const alert = @import("../alert.zig");
const capabilities = @import("../capabilities.zig");
const certificate = @import("../certificate.zig");
const CertificateChain = @import("../certificate_chain.zig").CertificateChain;
const Certificate = @import("../certificate_parser.zig");
const certificate_request = @import("../certificate_request.zig");
const client_hello = @import("../client_hello.zig");
const ClientHandshake = @import("../ClientHandshake.zig");
const ec_kex = @import("../ec_kex.zig");
const p256 = ec_kex.p256;
const p384 = ec_kex.p384;
const encrypted_extensions = @import("../encrypted_extensions.zig");
const EstablishedClientSession = @import("../EstablishedClientSession.zig");
const EstablishedSession = @import("../EstablishedSession.zig");
const extension_type = @import("../extension_type.zig");
const finished = @import("../finished.zig");
const frame = @import("../frame.zig");
const fuzz_compat = @import("../fuzz_compat.zig");
const handshake = @import("../handshake.zig");
const handshake_core = @import("../handshake_core.zig");
const hkdf = @import("../hkdf.zig");
const PskKind = hkdf.PskKind;
const hybrid_kex = @import("../hybrid_kex.zig");
const NamedGroup = @import("../kex.zig").NamedGroup;
const level = @import("../level.zig");
const memx = @import("../memx.zig");
const RecordLayer = @import("../RecordLayer.zig");
const root = @import("../root.zig");
const CipherSuite = root.CipherSuite;
const Random = root.Random;
const server_hello = @import("../server_hello.zig");
const ServerHandshake = @import("../ServerHandshake.zig");
const ClientAuthPolicy = ServerHandshake.ClientAuthPolicy;
const ClientFinishedError = ServerHandshake.ClientFinishedError;
const Config = ServerHandshake.Config;
const ConfiguredCredentials = ServerHandshake.ConfiguredCredentials;
const CredentialError = ServerHandshake.CredentialError;
const Credentials = ServerHandshake.Credentials;
const EarlyDataSkip = ServerHandshake.EarlyDataSkip;
const Event = ServerHandshake.Event;
const FlightError = ServerHandshake.FlightError;
const HandleError = ServerHandshake.HandleError;
const KeyPairs = ServerHandshake.KeyPairs;
const KeyUpdateRequest = ServerHandshake.KeyUpdateRequest;
const PrepareTicketError = ServerHandshake.PrepareTicketError;
const PskEntry = ServerHandshake.PskEntry;
const PskLookup = ServerHandshake.PskLookup;
const PskQuery = ServerHandshake.PskQuery;
const ReceiveEvent = ServerHandshake.ReceiveEvent;
const ServerConfig = ServerHandshake.ServerConfig;
const State = ServerHandshake.State;
const TicketParams = ServerHandshake.TicketParams;
const TicketPsk = ServerHandshake.TicketPsk;
const TicketSendError = ServerHandshake.TicketSendError;
const signature = @import("../signature.zig");
const SignatureScheme = @import("../signature_scheme.zig").SignatureScheme;
const HashArm = @import("../suite_state.zig").HashArm;
const Suite = @import("../suite_state.zig").Suite;
const traffic_secrets = @import("../traffic_secrets.zig");
const transcript_util = @import("../transcript.zig");
const wiremod = @import("../wire.zig");
const x25519 = @import("../x25519.zig");
const peer_layer = @import("peer_layer.zig");

var test_client_leaf_key_storage: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
var test_server_leaf_key_storage: [ServerHandshake.leaf_key_storage_len]u8 = undefined;

const compatibility_ccs_len = frame.header_len + 1;
const handshake_header_len = 4;
const max_new_session_tickets = handshake.max_post_handshake_new_session_tickets;
const max_post_handshake_messages = handshake.max_post_handshake_messages;
const max_retry_psk_identities = 8;
const max_ticket_identity_len = ServerHandshake.max_ticket_identity_len;
const max_out_len = ServerHandshake.max_out_len;
const selectPsk = ServerHandshake.selectPsk;
const ch_reassembly_buffer_size = ServerHandshake.ch_reassembly_buffer_size;
const HandshakeReader = handshake.Reader;
const HandshakeType = handshake.Type;

fn setScenarioCredentials(
    server: *ServerHandshake,
    certs_der: []const []const u8,
    signer: signature.Signer,
) CredentialError!void {
    server.server_credentials = .{ .single = try .init(.init(certs_der), signer) };
    try server.server_credentials.validate();
}

fn setScenarioCandidates(
    server: *ServerHandshake,
    candidates: []const Credentials,
) CredentialError!void {
    server.server_credentials = .{ .candidates = candidates };
    try server.server_credentials.validate();
}

fn sendAuthenticatedScenario(
    server: *ServerHandshake,
    certs_der: []const []const u8,
    signer: signature.Signer,
    plaintext: []u8,
    out: []u8,
) FlightError![]const u8 {
    _ = plaintext;
    try setScenarioCredentials(server, certs_der, signer);
    const record = (try server.sendServerFlight(out)).?;
    server.completeWrite();
    return record;
}

fn sendChainScenario(
    server: *ServerHandshake,
    chain: CertificateChain,
    signer: signature.Signer,
    plaintext: []u8,
    out: []u8,
) FlightError![]const u8 {
    _ = plaintext;
    server.server_credentials = .{ .single = try .init(chain, signer) };
    const record = (try server.sendServerFlight(out)).?;
    server.completeWrite();
    return record;
}

fn sendTestFlight(self: *ServerHandshake, out: []u8) ![]const u8 {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    signer.nonce_mode = .deterministic;
    self.server_credentials = .{ .single = try .init(
        .init(&.{serverEcdsaCertDer()}),
        signer.signer(),
    ) };
    const record = (try self.sendServerFlight(out)).?;
    self.completeWrite();
    return record;
}

// RFC 8446 §4.2.7 and RFC 10024 §4.1 — configured group lists contain only
// unique, implemented groups of their own kind.
test "ServerConfig.validate reports invalid lists and missing P-384 material" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var config: ServerConfig = .{};
    config.hybrid_groups = &.{ .x25519_mlkem768, .x25519_mlkem768 };
    try testing.expectError(error.InvalidHybridPolicy, config.validate(&keypairs));

    config.hybrid_groups = &.{.secp384r1_mlkem1024};
    if (capabilities.supportsHybridGroup(.server, .secp384r1_mlkem1024)) {
        try testing.expectError(error.MissingP384KeyPair, config.validate(&keypairs));
    } else {
        try testing.expectError(error.HybridGroupUnavailable, config.validate(&keypairs));
    }

    config.hybrid_groups = &.{};
    config.classical_groups = &.{.x25519_mlkem768};
    try testing.expectError(error.InvalidClassicalPolicy, config.validate(&keypairs));
    config.classical_groups = &.{ .secp256r1, .secp256r1 };
    try testing.expectError(error.InvalidClassicalPolicy, config.validate(&keypairs));
    config.classical_groups = &.{@fromBackingInt(@intCast(0x00ff))};
    try testing.expectError(error.InvalidClassicalPolicy, config.validate(&keypairs));
    if (comptime !capabilities.supportsGroup(.server, .x25519)) {
        config.classical_groups = &.{.x25519};
        try testing.expectError(error.ClassicalGroupUnavailable, config.validate(&keypairs));
    }
}

// RFC 8446 §4.2.7 — explicitly accepting P-384 requires the keypair needed to
// answer a P-384 key share, unlike the null default's capability-dependent list.
test "ServerConfig.validate requires P-384 material for an explicit P-384 list" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    const config: ServerConfig = .{
        .hybrid_groups = &.{},
        .classical_groups = &.{.secp384r1},
    };
    try testing.expectError(error.MissingP384KeyPair, config.validate(&keypairs));
}

// RFC 8446 §4.2.7 and RFC 10024 §4.1 — a supported hybrid and an explicit
// classical list with its P-384 keypair form a valid combined policy.
test "ServerConfig.validate accepts supported hybrid and classical lists" {
    if (!capabilities.supportsHybridGroup(.server, .x25519_mlkem768) or
        !capabilities.supportsGroup(.server, .x25519))
    {
        return error.SkipZigTest;
    }
    var config: Config = try testConfigWithP384();
    defer config.keypairs.secureZero();
    const server_config: ServerConfig = .{
        .hybrid_groups = &.{.x25519_mlkem768},
        .classical_groups = &.{ .x25519, .secp384r1 },
    };
    try server_config.validate(&config.keypairs);
}

// RFC 8446 §4.2.7 and RFC 10024 §4.1 — an empty classical list is valid when
// a supported hybrid list still gives the server a key-exchange group.
test "ServerConfig.validate accepts hybrid-required groups" {
    if (comptime capabilities.supportsHybridGroup(.server, .x25519_mlkem768)) {
        var keypairs: KeyPairs = try .init(try .generate());
        defer keypairs.secureZero();
        const config: ServerConfig = .{
            .hybrid_groups = &.{.x25519_mlkem768},
            .classical_groups = &.{},
        };
        try config.validate(&keypairs);
    }
}

// RFC 8446 §4.2.7 — an empty hybrid list and null classical list retain the
// classical build default, including on a backend with no hybrid groups.
test "ServerConfig.validate accepts classical-only default groups" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    const config: ServerConfig = .{
        .hybrid_groups = &.{},
        .classical_groups = null,
    };
    try config.validate(&keypairs);
}

// RFC 8446 §4.2.7, §4.2.9 — this engine offers only psk_dhe_ke, so two empty
// lists leave no way to complete a handshake and are invalid configuration.
test "ServerConfig.validate rejects two empty key-exchange group lists" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    const config: ServerConfig = .{
        .hybrid_groups = &.{},
        .classical_groups = &.{},
    };
    try testing.expectError(error.NoKeyExchangeGroups, config.validate(&keypairs));
}

// RFC 8449 §4 — server policy accepts the complete TLS 1.3 range and rejects
// values the record adapter cannot install safely.
test "ServerConfig.validate checks record_size_limit bounds" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    for ([_]u16{ 0, 63, 16386, 65535 }) |limit| {
        const config: ServerConfig = .{ .record_size_limit = limit };
        try testing.expectError(error.InvalidRecordSizeLimit, config.validate(&keypairs));
    }
    for ([_]u16{ 64, 8165, 16385 }) |limit| {
        const config: ServerConfig = .{ .record_size_limit = limit };
        try config.validate(&keypairs);
    }
}

fn parsedShareBytes(sh: server_hello.ServerHello) []const u8 {
    return switch (sh.key_share) {
        .x25519 => |k| k,
        .secp256r1 => |k| k,
        else => unreachable,
    };
}

fn testP256KeyPair() !p256.KeyPair {
    return .generateDeterministic(.init(@splat(0x5a)));
}

fn firstFlightGroupForTest() NamedGroup {
    return if (comptime root.capabilities.supportsGroup(.client, .x25519)) .x25519 else .secp256r1;
}

fn encodeClientHelloForTest(
    buf: []u8,
    key: x25519.PublicKey,
    server_name: ?[]const u8,
    alpn: root.AlpnProtocols,
) ![]u8 {
    return client_hello.encode(buf, try clientHelloParamsForTest(key, server_name, alpn));
}

/// Params for `encodeClientHelloForTest`: whichever group this build
/// advertises carries the first flight.
fn clientHelloParamsForTest(
    key: x25519.PublicKey,
    server_name: ?[]const u8,
    alpn: root.AlpnProtocols,
) !client_hello.EncodeParams {
    if (comptime root.capabilities.supportsGroup(.client, .x25519))
        return .{
            .random = .zero,
            .public_key = key,
            .server_name = server_name,
            .alpn_protocols = alpn,
        };
    const p256_key = try testP256KeyPair();
    return .{
        .random = .zero,
        .public_key = key,
        .public_key_p256 = p256_key.public_key,
        .server_name = server_name,
        .alpn_protocols = alpn,
    };
}

fn encodeClientHelloWithPskForTest(
    buf: []u8,
    key: x25519.PublicKey,
    server_name: ?[]const u8,
    alpn: root.AlpnProtocols,
    psk_mode: client_hello.PskKeyExchangeMode,
    identity: []const u8,
    obfuscated_ticket_age: u32,
    binder_len: u8,
    offer_early_data: bool,
) !client_hello.PskEncodeResult {
    const p256_key: ?p256.PublicKey = if (comptime firstFlightGroupForTest() == .x25519)
        null
    else
        (try testP256KeyPair()).public_key;
    const params: client_hello.EncodeParams = .{
        .random = .zero,
        .public_key = key,
        .public_key_p256 = p256_key,
        .server_name = server_name,
        .alpn_protocols = alpn,
    };
    return client_hello.encodeWithPsk(buf, params, .{
        .mode = psk_mode,
        .identity = identity,
        .obfuscated_ticket_age = obfuscated_ticket_age,
        .binder_len = binder_len,
        .early_data = if (offer_early_data) .offer else .none,
    });
}

/// These tests rewrite an X25519 first flight or hand-build the default
/// transcript, which an approved-only build does not produce. Their subject is
/// the default profile, so they do not apply there.
fn skipOutsideDefaultFirstFlight() error{SkipZigTest}!void {
    if (!root.capabilities.supportsGroup(.client, .x25519)) return error.SkipZigTest;
}

/// The classical groups this build's client can advertise and key, X25519
/// first. An approved-only build implements P-256 but not X25519, and a
/// ClientHello that advertises a group the build cannot do is rejected by the
/// encoder before any server sees it (#261). Empty only if the client can key
/// neither group, which no supported build does.
fn offerableGroups() []const NamedGroup {
    const has_x25519 = root.capabilities.supportsGroup(.client, .x25519);
    const has_p256 = root.capabilities.supportsGroup(.client, .secp256r1);
    if (has_x25519 and has_p256) return &.{ .x25519, .secp256r1 };
    if (has_x25519) return &.{.x25519};
    if (has_p256) return &.{.secp256r1};
    return &.{};
}

/// Drive a fixed ClientHello through the public core for record-adapter tests.
fn injectClientHelloForTest(client: *ClientHandshake, msg: []const u8) void {
    var slots: [2]level.Output = undefined;
    client.core.queue = .init(&slots);
    client.core.start(msg) catch unreachable;
    while (client.core.next()) |_| {}
    client.core.queue = .init(&.{});
}

// Test fixture accessors. Wrapped in functions so the @import of
// fixtures is never analyzed unless a test actually calls these —
// the published tarball doesn't include the fixtures module.
// Issue #66.
fn testCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.server_cert_der;
}
fn serverEcdsaCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.server_ecdsa_cert_der;
}
fn serverEcdsaScalar() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.server_ecdsa_scalar;
}
fn ed25519CertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.ed25519_cert_der;
}
fn ed25519Pkcs8Der() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.native_ed25519_pkcs8_der;
}
fn serverRsaPssCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.rsa_pss_cert_der;
}
fn serverRsaPssSignedCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.rsa_pss_signed_cert_der;
}
fn serverRsaPssKeyPem() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return f.rsa_pss_key_pem;
}
fn clientEcdsaCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.client_ecdsa_cert_der;
}
fn clientEcdsaScalar() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.client_ecdsa_scalar;
}

/// First hybrid group this backend supports that can force a HelloRetryRequest
/// (advertised in supported_groups without an initial client key_share). Used
/// by the §4.2.10 HRR decline tests; the classical groups cannot force HRR
/// from the real client engine because it always sends shares for them.
fn firstSupportedHrrTriggerGroup() ?NamedGroup {
    const candidates = [_]NamedGroup{ .x25519_mlkem768, .secp256r1_mlkem768 };
    for (candidates) |group| {
        if (capabilities.supportsHybridGroup(.server, group)) return group;
    }
    return null;
}
const test_p256_seed_a = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
    "101112131415161718191a1b1c1d1e1f");
const test_p256_seed_b = stdx.fmt.comptimeHex("202122232425262728292a2b2c2d2e2f" ++
    "303132333435363738393a3b3c3d3e3f");
const test_p384_seed_a = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
    "101112131415161718191a1b1c1d1e1f" ++
    "202122232425262728292a2b2c2d2e2f");
const test_p384_seed_b = stdx.fmt.comptimeHex("303132333435363738393a3b3c3d3e3f" ++
    "404142434445464748494a4b4c4d4e4f" ++
    "505152535455565758595a5b5c5d5e5f");

fn clientHelloWithKeyShareGroup(
    out: []u8,
    client_hello_msg: []const u8,
    group: u16,
) []const u8 {
    @memcpy(out[0..client_hello_msg.len], client_hello_msg);
    var i: usize = 0;
    while (i + 9 < client_hello_msg.len) : (i += 1) {
        // key_share extension: type 0x0033, then its two length fields. The
        // entry's group id sits six bytes in, whichever group the flight
        // carries.
        if (out[i] == 0x00 and out[i + 1] == 0x33 and out[i + 2] == 0x00) {
            out[i + 6] = @truncate(group >> 8);
            out[i + 7] = @truncate(group);
            return out[0..client_hello_msg.len];
        }
    }
    unreachable;
}

fn clientHelloWithP256KeyShare(
    out: []u8,
    client_hello_msg: []const u8,
    public_key: p256.PublicKey,
) []const u8 {
    // An approved-only build's first flight already carries a P-256 share, so
    // there is no X25519 entry to widen.
    if (comptime !root.capabilities.supportsGroup(.client, .x25519)) {
        @memcpy(out[0..client_hello_msg.len], client_hello_msg);
        return out[0..client_hello_msg.len];
    }
    @memcpy(out[0..client_hello_msg.len], client_hello_msg);
    var i: usize = 0;
    while (i + 4 < client_hello_msg.len) : (i += 1) {
        if (out[i] == 0x00 and out[i + 1] == 0x0a and out[i + 2] == 0x00 and out[i + 3] == 0x04) {
            out[i + 6] = 0x00;
            out[i + 7] = @intCast(@backingInt(NamedGroup.secp256r1));
            break;
        }
    } else unreachable;

    i = 0;
    while (i + 4 < client_hello_msg.len) : (i += 1) {
        if (out[i] == 0x00 and out[i + 1] == 0x33 and
            out[i + 2] == 0x00 and out[i + 3] == 0x26) break;
    } else unreachable;

    const old_total: usize = 4 + 0x26;
    const new_ext_len: u16 = 2 + 2 + 2 + p256.public_length;
    const new_total: usize = 4 + new_ext_len;
    const delta = new_total - old_total;
    const tail_src = i + old_total;
    @memmove(
        out[tail_src + delta .. client_hello_msg.len + delta],
        out[tail_src..client_hello_msg.len],
    );
    out[i..][0..10].* = .{
        0x00, 0x33,
        0x00, @intCast(new_ext_len),
        0x00, @intCast(2 + 2 + p256.public_length),
        0x00, @intCast(@backingInt(NamedGroup.secp256r1)),
        0x00, @intCast(p256.public_length),
    };
    @memcpy(out[i + 10 ..][0..p256.public_length], &public_key.data);

    const new_len = client_hello_msg.len + delta;
    const body_len: u24 = @intCast(new_len - handshake_header_len);
    out[1] = @truncate(body_len >> 16);
    out[2] = @truncate(body_len >> 8);
    out[3] = @truncate(body_len);
    const extensions_len_offset = clientHelloExtensionsLenOffset(out[0..new_len]);
    const ext_len = memx.readInt(u16, out[extensions_len_offset..][0..2]);
    memx.writeInt(u16, out[extensions_len_offset..][0..2], ext_len + @as(u16, @intCast(delta)));
    return out[0..new_len];
}

fn clientHelloExtensionsLenOffset(client_hello_msg: []const u8) usize {
    var offset: usize = handshake_header_len + 2 + 32;
    offset += 1 + client_hello_msg[offset];
    const suites_len = memx.readInt(u16, client_hello_msg[offset..][0..2]);
    offset += 2 + suites_len;
    offset += 1 + client_hello_msg[offset];
    return offset;
}

fn patchClientHelloKeyShareGroup(client_hello_msg: []u8, group: u16) void {
    var i: usize = 0;
    while (i + 9 < client_hello_msg.len) : (i += 1) {
        if (client_hello_msg[i] == 0x00 and client_hello_msg[i + 1] == 0x33) {
            client_hello_msg[i + 6] = @truncate(group >> 8);
            client_hello_msg[i + 7] = @truncate(group);
            return;
        }
    }
    unreachable;
}

fn compatibilityClientHello(
    out: []u8,
    client_hello_msg: []const u8,
    session_id: []const u8,
) []const u8 {
    assert(session_id.len <= 32);
    const session_id_len_offset = 38; // header(4) + legacy_version(2) + random(32)
    const session_id_offset = session_id_len_offset + 1;
    const compat_len = client_hello_msg.len + session_id.len;
    @memcpy(out[0..session_id_offset], client_hello_msg[0..session_id_offset]);
    @memcpy(out[session_id_offset..][0..session_id.len], session_id);
    @memcpy(
        out[session_id_offset + session_id.len .. compat_len],
        client_hello_msg[session_id_offset..],
    );
    out[session_id_len_offset] = @intCast(session_id.len);
    const body_len: u24 = @intCast(compat_len - handshake_header_len);
    out[1] = @truncate(body_len >> 16);
    out[2] = @truncate(body_len >> 8);
    out[3] = @truncate(body_len);
    return out[0..compat_len];
}

fn testConfig(keypair: x25519.KeyPair) !Config {
    var keypairs: KeyPairs = try .init(keypair);
    keypairs.p256 = try .generateDeterministic(.init(@splat(0x54)));
    return .{ .keypairs = keypairs, .random = .zero };
}

fn testConfigWithP384() !Config {
    return .{
        .keypairs = .initWithP256P384(
            try .generate(),
            try .generateDeterministic(.init(test_p256_seed_b)),
            try .generateDeterministic(.init(test_p384_seed_b)),
        ),
        .random = .zero,
    };
}

fn acceptClientHelloMessageForTest(
    server: *ServerHandshake,
    msg: []const u8,
    record: []u8,
    out: []u8,
) ![]const u8 {
    const header: frame.Header = .init(.handshake, @intCast(msg.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..msg.len], msg);
    return server.acceptClientHello(record[0 .. frame.header_len + msg.len], out);
}

fn helloRetryGroupForTest(record: []const u8) !NamedGroup {
    const header = try frame.parseHeader(record);
    const hrr = try server_hello.parseHelloRetryRequest(
        record[frame.header_len..][0..header.length()],
    );
    return hrr.selected_group.?;
}

fn rewriteSignatureSchemeListForTest(ext_data: []u8, schemes: []const SignatureScheme) void {
    assert(schemes.len != 0);
    var i: usize = 2;
    while (i < ext_data.len) : (i += 2) {
        const scheme = schemes[(i - 2) / 2 % schemes.len];
        memx.writeInt(u16, ext_data[i..][0..2], @backingInt(scheme));
    }
}

fn removeClientHelloExtensionForTest(
    ch: []u8,
    ext_type: extension_type.ExtensionType,
) []u8 {
    const ext_len_off = clientHelloExtensionsLenOffset(ch);
    const exts_len = memx.readInt(u16, ch[ext_len_off..][0..2]);
    var pos = ext_len_off + 2;
    const exts_end = pos + exts_len;
    const target = @backingInt(ext_type);
    while (pos + 4 <= exts_end) {
        const et = memx.readInt(u16, ch[pos..][0..2]);
        const el = memx.readInt(u16, ch[pos + 2 ..][0..2]);
        const next_pos = pos + 4 + el;
        if (et == target) {
            const removed = next_pos - pos;
            @memmove(ch[pos .. ch.len - removed], ch[next_pos..]);
            const new_len = ch.len - removed;
            memx.writeInt(u16, ch[ext_len_off..][0..2], exts_len - @as(u16, @intCast(removed)));
            const body_len: u24 = @intCast(new_len - handshake_header_len);
            ch[1] = @truncate(body_len >> 16);
            ch[2] = @truncate(body_len >> 8);
            ch[3] = @truncate(body_len);
            return ch[0..new_len];
        }
        pos = next_pos;
    }
    unreachable;
}

fn encodeClientHelloWithSignatureOffersForTest(
    out: []u8,
    client_keypair: x25519.KeyPair,
    sig_schemes: []const SignatureScheme,
    cert_sig_schemes: ?[]const SignatureScheme,
) ![]const u8 {
    const raw = try encodeClientHelloForTest(out, client_keypair.public_key, null, &.{});
    const sig_algs = @constCast(client_hello.extension(
        raw,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    rewriteSignatureSchemeListForTest(sig_algs, sig_schemes);
    if (cert_sig_schemes) |cert_schemes| {
        const sig_algs_cert = @constCast(client_hello.extension(
            raw,
            @backingInt(extension_type.ExtensionType.signature_algorithms_cert),
        ) orelse unreachable);
        rewriteSignatureSchemeListForTest(sig_algs_cert, cert_schemes);
        return raw;
    }
    return removeClientHelloExtensionForTest(out[0..raw.len], .signature_algorithms_cert);
}

fn acceptWithSignatureOffersForTest(
    server: *ServerHandshake,
    sig_schemes: []const SignatureScheme,
    cert_sig_schemes: ?[]const SignatureScheme,
    out: []u8,
) ![]const u8 {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloWithSignatureOffersForTest(
        &ch_buf,
        client_keypair,
        sig_schemes,
        cert_sig_schemes,
    );
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    return server.acceptClientHello(record[0 .. frame.header_len + ch.len], out);
}

fn leafCertificateFromFlightForTest(
    record: []const u8,
    rx: *RecordLayer,
    out: []u8,
) ![]const u8 {
    var wire_record: [4096]u8 = undefined;
    @memcpy(wire_record[0..record.len], record);
    const dec = try rx.decrypt(wire_record[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    var hr: HandshakeReader = .init(dec.content);
    while (try hr.next()) |msg| {
        if (msg.type != .certificate) continue;
        // RFC 8446 §4.4.2: header(4) + context_len(1) + context + list_len(3) + cert_len(3) + cert
        const ctx_len = msg.raw[4];
        const first_cert_off = 4 + 1 + ctx_len + 3;
        const cert_len = memx.readInt(u24, msg.raw[first_cert_off..][0..3]);
        const cert = msg.raw[first_cert_off + 3 ..][0..cert_len];
        @memcpy(out[0..cert.len], cert);
        return out[0..cert.len];
    }
    return error.MissingCertificate;
}

fn acceptWithSignatureSchemesForTest(
    server: *ServerHandshake,
    schemes: []const SignatureScheme,
    out: []u8,
) ![]const u8 {
    assert(schemes.len != 0);
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const sig_algs = @constCast(client_hello.extension(
        ch,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    var i: usize = 2;
    while (i < sig_algs.len) : (i += 2) {
        const scheme = schemes[(i - 2) / 2 % schemes.len];
        memx.writeInt(u16, sig_algs[i..][0..2], @backingInt(scheme));
    }
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    return server.acceptClientHello(record[0 .. frame.header_len + ch.len], out);
}

fn certificateVerifySchemeForTest(record: []const u8, rx: *RecordLayer) !SignatureScheme {
    var wire_record: [4096]u8 = undefined;
    @memcpy(wire_record[0..record.len], record);
    const dec = try rx.decrypt(wire_record[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    var hr: HandshakeReader = .init(dec.content);
    while (try hr.next()) |msg| {
        if (msg.type != .certificate_verify) continue;
        return @fromBackingInt(memx.readInt(u16, msg.raw[4..6]));
    }
    return error.MissingCertificateVerify;
}

fn clientHelloCipherSuites(client_hello_msg: []u8) []u8 {
    const suites_len_offset = handshake_header_len + 2 + 32 + 1;
    const suites_len = memx.readInt(u16, client_hello_msg[suites_len_offset..][0..2]);
    return client_hello_msg[suites_len_offset + 2 ..][0..suites_len];
}

fn patchClientHelloCipherSuites(client_hello_msg: []u8, recognized: ?CipherSuite) void {
    const suites = clientHelloCipherSuites(client_hello_msg);
    for (0..suites.len / 2) |i| {
        memx.writeInt(u16, suites[i * 2 ..][0..2], @intCast(0x1234 + i));
    }
    if (recognized) |suite| {
        const entry = suites.len / 4;
        memx.writeInt(u16, suites[entry * 2 ..][0..2], @backingInt(suite));
    }
}

// RFC 8446 §6 — alerts before handshake protection are plaintext records.
test "sendAlert: plaintext fatal alert before ClientHello" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [16]u8 = undefined;
    const rec = try hs.sendAlert(.decode_error, &out);
    try testing.expectEqualSlices(u8, &.{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x32 }, rec);
    try testing.expectError(error.PendingWrite, hs.sendAlert(.decode_error, &out));
}

// RFC 8446 §6.1 — close_notify is sent as a warning-level alert.
test "sendAlert: encrypted close_notify after handshake" {
    var server = try connectedTestServer();
    defer server.deinit();
    var peer = try peer_layer.fromServerTx(&server);
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try server.sendAlert(.close_notify, &out);

    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(.alert, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x00 }, dec.content);
}

// RFC 8446 §D.4 — CCS before ClientHello is outside the compatibility window.
test "handleRecord: rejects ChangeCipherSpec before ClientHello" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §D.4 — a compatibility CCS with exactly payload 0x01 is ignored
// after ClientHello and before the peer Finished.
test "handleRecord: drops valid ChangeCipherSpec while waiting for client Finished" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    _ = try hs.handleRecord(record[0 .. frame.header_len + ch.len], &out);
    hs.completeWrite();

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectEqual(Event.none, try hs.handleRecord(&ccs, &out));
}

// RFC 8446 §D.4 — any CCS payload other than exactly byte 0x01 is invalid.
test "handleRecord: rejects malformed ChangeCipherSpec payload" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    _ = try hs.handleRecord(record[0 .. frame.header_len + ch.len], &out);
    hs.completeWrite();

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x02 };
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §5 — server handleRecord emits ServerHello and blocks until written.
test "handleRecord: ClientHello returns ServerHello write and enforces pending write" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    const ev = try hs.handleRecord(record[0 .. frame.header_len + ch.len], &out);
    try testing.expectEqual(.wait_client_finished, hs.state());
    const written = ev.write;
    const hdr = try frame.parseHeader(written);
    try testing.expectEqual(.handshake, hdr.content_type);
    try testing.expectError(
        error.PendingWrite,
        hs.handleRecord(record[0 .. frame.header_len + ch.len], &out),
    );
    hs.completeWrite();
}

// RFC 8446 §5.1 — handshake records cannot carry zero-length fragments.
test "handleRecord: zero-length plaintext handshake is rejected" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var rec = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x00 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&rec, &out));
}

// RFC 8446 §5.1 — application_data is invalid before the handshake completes.
test "handleRecord: rejects application_data before connected" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var rec = [_]u8{ 0x17, 0x03, 0x03, 0x00, 0x05 } ++ @as([5]u8, @splat(0));
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&rec, &out));
}

test "acceptClientHello: emits ServerHello and installs handshake keys" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{ "h2", "http/1.1" },
    );
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer hs.deinit();
    hs.core.alpn = &.{"http/1.1"};
    var out: [2048]u8 = undefined;
    const sh_record = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    try testing.expectEqual(.wait_client_finished, hs.state());
    try testing.expectEqualStrings("http/1.1", hs.selectedAlpnProtocol().?);

    const hdr = try frame.parseHeader(sh_record);
    try testing.expectEqual(.handshake, hdr.content_type);
    try testing.expectEqual(frame.header_len + @as(usize, hdr.length()), sh_record.len);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqual(.aes_128_gcm_sha256, sh.cipher_suite);
    // The echo comes from the keypair the server actually used, which for the
    // P-256 case is generated inside the config.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    if (offers_x25519) {
        try testing.expectEqualSlices(
            u8,
            &server_keypair.public_key.data,
            parsedShareBytes(sh),
        );
    } else {
        // The server derives its P-256 key lazily, so its public key is not
        // materialized here; check the echo's shape, and the client below
        // verifies the exchange end to end.
        try testing.expectEqual(p256.public_length, parsedShareBytes(sh).len);
        try testing.expectEqual(@as(u8, 0x04), parsedShareBytes(sh)[0]);
    }

    var client_hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client_hs.deinit();
    injectClientHelloForTest(&client_hs, ch);
    try client_hs.processServerHello(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqualSlices(u8, &client_hs.rx.iv.data, &hs.tx.iv.data);
    try testing.expectEqualSlices(u8, &client_hs.tx.iv.data, &hs.rx.iv.data);
}

// RFC 8446 Appendix D.4 — if the client sends a non-empty legacy_session_id,
// the server sends a compatibility ChangeCipherSpec after ServerHello and
// before the encrypted handshake flight.
// RFC 8446 §4.1.4 — when ClientHello offers X25519 in supported_groups but no
// X25519 KeyShareEntry, the server sends HRR requesting X25519.
// RFC 8446 §4.2.7, §4.2.8 — a server that supports secp256r1 may select a
// P-256 key share when the client offers only that implemented group.
test "acceptClientHello: negotiates secp256r1 key share" {
    const client_x25519: x25519.KeyPair = try .generate();
    const server_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const server_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_b));

    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_x25519.public_key, null, &.{});
    var p256_ch_buf: [768]u8 = undefined;
    const p256_ch = clientHelloWithP256KeyShare(&p256_ch_buf, ch, client_p256.public_key);
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(p256_ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..p256_ch.len], p256_ch);

    var hs: ServerHandshake = .init(
        .{},
        .{
            .keypairs = .initWithP256(server_x25519, server_p256),
            .random = .zero,
        },
    );
    defer hs.deinit();
    var out: [512]u8 = undefined;
    const sh_record = try hs.acceptClientHello(
        record[0 .. frame.header_len + p256_ch.len],
        &out,
    );

    const hdr = try frame.parseHeader(sh_record);
    const sh = sh_record[frame.header_len..][0..hdr.length()];
    var found_p256_key_share = false;
    var i: usize = 0;
    while (i + 4 < sh.len) : (i += 1) {
        if (sh[i] == 0x00 and sh[i + 1] == 0x33) {
            try testing.expectEqualSlices(
                u8,
                &.{ 0x00, 0x45, 0x00, 0x17, 0x00, 0x41 },
                sh[i + 2 ..][0..6],
            );
            try testing.expectEqualSlices(
                u8,
                &server_p256.public_key.data,
                sh[i + 8 ..][0..p256.public_length],
            );
            found_p256_key_share = true;
            break;
        }
    }
    try testing.expect(found_p256_key_share);
    try testing.expectEqual(NamedGroup.secp256r1, hs.core.negotiatedGroup().?);
    try testing.expectEqual(.wait_client_finished, hs.state());
}

const ClientShareForTest = enum { x25519, secp256r1 };

// RFC 7748 §6.1 — Alice's scalar and public key: a deferred X25519 key must
// derive to exactly this.
const test_x25519_seed = stdx.fmt.comptimeHex("77076d0a7318a57d3c16c17251b26645" ++
    "df4c2f87ebc0992ab177fba51db92c2a");
const test_x25519_public = stdx.fmt.comptimeHex("8520f0098930a754748b7ddcb43ef75a" ++
    "0dbf3a0d26381af4eba4a98eaa9b4e6a");

fn deferredServerHello(
    hs: *ServerHandshake,
    server_p256_secret: p256.SecretKey,
    client_share: ClientShareForTest,
    out: []u8,
) !server_hello.ServerHello {
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [512]u8 = undefined;
    const x25519_ch = try encodeClientHelloForTest(&ch_buf, client_x25519.public_key, null, &.{});
    var p256_ch_buf: [768]u8 = undefined;
    const ch = switch (client_share) {
        .x25519 => x25519_ch,
        .secp256r1 => clientHelloWithP256KeyShare(&p256_ch_buf, x25519_ch, client_p256.public_key),
    };
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    hs.* = .init(
        .{},
        .{
            .keypairs = .initDeferred(.init(test_x25519_seed), server_p256_secret),
            .random = .zero,
        },
    );
    const sh_record = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], out);
    const hdr = try frame.parseHeader(sh_record);
    return server_hello.parse(sh_record[frame.header_len..][0..hdr.length()]);
}

// RFC 8446 §4.2.8, RFC 7748 §6.1 — selecting X25519 derives the deferred
// X25519 key, never the unused P-256 one, and the ServerHello share is the
// scalar's public key.
test "acceptClientHello: X25519 selection derives only the deferred X25519 key" {
    try skipOutsideDefaultFirstFlight();
    var hs: ServerHandshake = undefined;
    var out: [512]u8 = undefined;
    const sh = try deferredServerHello(&hs, .init(test_p256_seed_b), .x25519, &out);
    defer hs.deinit();
    try testing.expectEqual(NamedGroup.x25519, hs.core.negotiatedGroup().?);
    // ServerHello commit wipes the ephemeral keypairs; the wire share proves
    // the selected X25519 key was derived.
    try testing.expect(hs.core.keypairs == null);
    try testing.expectEqualSlices(u8, &test_x25519_public, sh.key_share.x25519);
}

// RFC 8446 §4.2.8.2 — selecting secp256r1 derives the deferred P-256 key,
// never the unused X25519 one, and the ServerHello share is the scalar's
// SEC1 point.
test "acceptClientHello: P-256 selection never derives the deferred X25519 key" {
    const expected = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_b));
    var hs: ServerHandshake = undefined;
    var out: [512]u8 = undefined;
    const sh = try deferredServerHello(&hs, .init(test_p256_seed_b), .secp256r1, &out);
    defer hs.deinit();
    try testing.expectEqual(NamedGroup.secp256r1, hs.core.negotiatedGroup().?);
    try testing.expect(hs.core.keypairs == null);
    try testing.expectEqualSlices(u8, &expected.public_key.data, sh.key_share.secp256r1);
    try testing.expectEqual(.wait_client_finished, hs.state());
}

// SEC 1 §3.2.1 — an invalid deferred scalar is redrawn at selection time. The
// handshake proceeds on a consistent keypair instead of failing.
test "acceptClientHello: an invalid deferred P-256 scalar is redrawn" {
    var hs: ServerHandshake = undefined;
    var out: [512]u8 = undefined;
    const sh = try deferredServerHello(&hs, .init(@splat(0)), .secp256r1, &out);
    defer hs.deinit();
    try testing.expectEqual(NamedGroup.secp256r1, hs.core.negotiatedGroup().?);
    try testing.expect(hs.core.keypairs == null);
    try testing.expectEqual(p256.public_length, sh.key_share.secp256r1.len);
    try testing.expectEqual(@as(u8, 0x04), sh.key_share.secp256r1[0]);
}

// RFC 8446 §4.2.8.2, §7.1 — client and server derive matching handshake keys
// when the only offered key share is secp384r1.
test "acceptClientHello: negotiates secp384r1 key share" {
    const client_x25519: x25519.KeyPair = try .generate();
    const server_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const server_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_b));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    const server_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_b));

    var p384_ch_buf: [768]u8 = undefined;
    const p384_ch = (try client_hello.encodeRetry(&p384_ch_buf, .{
        .random = .zero,
        .x25519_public_key = client_x25519.public_key,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = .secp384r1,
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(p384_ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..p384_ch.len], p384_ch);

    var hs: ServerHandshake = .init(
        .{},
        .{
            .keypairs = .initWithP256P384(server_x25519, server_p256, server_p384),
            .random = .zero,
        },
    );
    defer hs.deinit();
    var out: [512]u8 = undefined;
    const sh_record = try hs.acceptClientHello(
        record[0 .. frame.header_len + p384_ch.len],
        &out,
    );
    try testing.expectEqual(NamedGroup.secp384r1, hs.core.negotiatedGroup().?);

    const hdr = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqualSlices(u8, &server_p384.public_key.data, sh.key_share.secp384r1);

    var client_hs: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256P384(client_x25519, client_p256, client_p384),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client_hs.deinit();
    injectClientHelloForTest(&client_hs, p384_ch);
    try client_hs.processServerHello(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqualSlices(u8, &client_hs.rx.iv.data, &hs.tx.iv.data);
    try testing.expectEqualSlices(u8, &client_hs.tx.iv.data, &hs.rx.iv.data);
}

// RFC 8446 §4.1.4 — if the server selects P-256 and the ClientHello omitted a
// matching share, the retry request names secp256r1.
test "acceptClientHello: emits HelloRetryRequest for missing secp256r1 key share" {
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_x25519.public_key, null, &.{});
    var p256_ch_buf: [768]u8 = undefined;
    const p256_ch = clientHelloWithP256KeyShare(&p256_ch_buf, ch, client_p256.public_key);
    patchClientHelloKeyShareGroup(p256_ch_buf[0..p256_ch.len], 0x6a6a);

    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(p256_ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..p256_ch.len], p256_ch);

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var out: [256]u8 = undefined;
    const hrr_record = try server.acceptClientHello(
        record[0 .. frame.header_len + p256_ch.len],
        &out,
    );
    const hrr_hdr = try frame.parseHeader(hrr_record);
    const hrr = try server_hello.parseHelloRetryRequest(
        hrr_record[frame.header_len..][0..hrr_hdr.length()],
    );
    try testing.expectEqual(NamedGroup.secp256r1, hrr.selected_group.?);
}

// RFC 8446 §4.2.7 — a null classical list preserves the default server
// preference rather than following the ClientHello's share order.
test "acceptClientHello: null classical_groups preserves default selection" {
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch: []const u8 = if (comptime capabilities.supportsGroup(.client, .x25519))
        try client_hello.encode(&ch_buf, .{
            .random = .zero,
            .public_key = client_x25519.public_key,
            .public_key_p256 = client_p256.public_key,
            .advertised_groups = &.{ .secp256r1, .x25519 },
            .key_share_groups = &.{ .secp256r1, .x25519 },
        })
    else
        try client_hello.encode(&ch_buf, .{
            .random = .zero,
            .public_key = client_x25519.public_key,
            .public_key_p256 = client_p256.public_key,
            .advertised_groups = &.{.secp256r1},
            .key_share_groups = &.{.secp256r1},
        });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = null,
    }, try testConfig(try .generate()));
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    _ = try acceptClientHelloMessageForTest(&server, ch, &record, &out);
    try testing.expectEqual(firstFlightGroupForTest(), server.negotiatedGroup().?);
}

// RFC 8446 §4.2.7 — an empty classical list refuses an X25519-only offer,
// leaves the engine rolled back, and writes no response bytes.
test "acceptClientHello: empty classical_groups rejects X25519-only ClientHello" {
    try skipOutsideDefaultFirstFlight();
    const client_x25519: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .advertised_groups = &.{.x25519},
        .key_share_groups = &.{.x25519},
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{},
    }, try testConfig(try .generate()));
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = @splat(0xa5);
    try testing.expectError(
        error.KeyExchangePolicyRejected,
        acceptClientHelloMessageForTest(&server, ch, &record, &out),
    );
    try testing.expectEqual(State.wait_ch, server.state());
    try testing.expect(mem.allEqual(u8, &out, 0xa5));
}

// RFC 8446 §4.2.7 — a refusal for group reasons keeps the offer reportable: the
// caller can name the groups the peer sent instead of guessing why it was refused.
test "acceptClientHello: a refused ClientHello keeps its offered groups (#261)" {
    const groups = offerableGroups();
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .public_key_p256 = client_p256.public_key,
        .advertised_groups = groups,
        .key_share_groups = groups,
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{},
    }, try testConfig(try .generate()));
    defer server.deinit();
    for (groups) |group| try testing.expect(!server.peerOfferedGroup(group));
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    try testing.expectError(
        error.KeyExchangePolicyRejected,
        acceptClientHelloMessageForTest(&server, ch, &record, &out),
    );
    try testing.expectEqual(State.wait_ch, server.state());
    for (groups) |group| try testing.expect(server.peerOfferedGroup(group));
    try testing.expect(!server.peerOfferedGroup(.secp384r1));
}

// RFC 8446 §4.2.7 — the offer belongs to the last ClientHello that parsed: a
// second ClientHello replaces it, and one that does not parse leaves it alone.
test "acceptClientHello: a later ClientHello replaces the offered groups (#261)" {
    // This one pins replacement between two different offers, so it needs both
    // X25519 and P-256; the differential-less approved-only build skips it.
    try skipOutsideDefaultFirstFlight();
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .advertised_groups = &.{.x25519},
        .key_share_groups = &.{.x25519},
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{},
    }, try testConfig(try .generate()));
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    try testing.expectError(
        error.KeyExchangePolicyRejected,
        acceptClientHelloMessageForTest(&server, ch, &record, &out),
    );
    try testing.expect(server.peerOfferedGroup(.x25519));

    var p256_ch_buf: [768]u8 = undefined;
    const p256_ch = try client_hello.encode(&p256_ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .public_key_p256 = client_p256.public_key,
        .advertised_groups = &.{.secp256r1},
        .key_share_groups = &.{.secp256r1},
    });
    try testing.expectError(
        error.KeyExchangePolicyRejected,
        acceptClientHelloMessageForTest(&server, p256_ch, &record, &out),
    );
    try testing.expect(!server.peerOfferedGroup(.x25519));
    try testing.expect(server.peerOfferedGroup(.secp256r1));

    // A ClientHello that does not parse is not an offer and replaces nothing.
    // The parse error itself is not this test's assertion.
    const malformed: [8]u8 = @splat(0x01);
    if (acceptClientHelloMessageForTest(&server, &malformed, &record, &out)) |_| {
        return error.ExpectedParseFailure;
    } else |_| {}
    try testing.expect(server.peerOfferedGroup(.secp256r1));
}

// RFC 8446 §4.2.7 — a real listener refuses through `handleRecord`, which
// runs the ClientHello against a staged copy of the handshake. The offer must
// survive that rollback too, not only `acceptClientHello` (#261).
test "handleRecord: a refused ClientHello keeps its offered groups (#261)" {
    const groups = offerableGroups();
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .public_key_p256 = client_p256.public_key,
        .advertised_groups = groups,
        .key_share_groups = groups,
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{},
    }, try testConfig(try .generate()));
    defer server.deinit();
    for (groups) |group| try testing.expect(!server.peerOfferedGroup(group));

    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var out: [512]u8 = undefined;

    try testing.expectError(
        error.KeyExchangePolicyRejected,
        server.handleRecord(record[0 .. frame.header_len + ch.len], &out),
    );
    try testing.expectEqual(State.wait_ch, server.state());
    for (groups) |group| try testing.expect(server.peerOfferedGroup(group));
    try testing.expect(!server.peerOfferedGroup(.secp384r1));
}

// #261 — the peer report is copied back on every failure, not only the policy
// refusal. This ClientHello parses (so the offer is recorded) and is then
// refused for its cipher suites; the offer is still reportable afterwards.
test "handleRecord: an unsupported cipher suite keeps the offered groups (#261)" {
    const groups = offerableGroups();
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .public_key_p256 = client_p256.public_key,
        .advertised_groups = groups,
        .key_share_groups = groups,
    });
    patchClientHelloCipherSuites(ch, null);
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = null,
    }, try testConfig(try .generate()));
    defer server.deinit();

    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var out: [512]u8 = undefined;

    try testing.expectError(
        error.UnsupportedCipherSuite,
        server.handleRecord(record[0 .. frame.header_len + ch.len], &out),
    );
    try testing.expectEqual(State.wait_ch, server.state());
    try testing.expect(server.peerOfferedGroup(groups[0]));
    try testing.expect(!server.peerOfferedGroup(.secp384r1));
}

// #261 — the retained offer is per-handshake state: a deinit and re-init must
// not answer for the previous connection.
test "peerOfferedGroup: a re-initialized handshake forgets the old offer (#261)" {
    const groups = offerableGroups();
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .public_key_p256 = client_p256.public_key,
        .advertised_groups = groups,
        .key_share_groups = groups,
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{},
    }, try testConfig(try .generate()));
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    try testing.expectError(
        error.KeyExchangePolicyRejected,
        acceptClientHelloMessageForTest(&server, ch, &record, &out),
    );
    try testing.expect(server.peerOfferedGroup(groups[0]));
    server.deinit();

    server = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{},
    }, try testConfig(try .generate()));
    defer server.deinit();
    try testing.expect(!server.peerOfferedGroup(groups[0]));
}

// RFC 8446 §4.2.7 — a completed selection still reports the whole offer the
// peer made, not only the group that was chosen.
test "acceptClientHello: an accepted ClientHello reports its offered groups (#261)" {
    const groups = offerableGroups();
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .public_key_p256 = client_p256.public_key,
        .advertised_groups = groups,
        .key_share_groups = groups,
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = null,
    }, try testConfig(try .generate()));
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    _ = try acceptClientHelloMessageForTest(&server, ch, &record, &out);
    try testing.expect(server.negotiatedGroup() != null);
    for (groups) |group| try testing.expect(server.peerOfferedGroup(group));
    try testing.expect(!server.peerOfferedGroup(.secp384r1));
}

// RFC 8446 §4.2.7 and RFC 10024 §4.1 — an implemented hybrid outside the
// configured hybrid list is a policy rejection when classical groups are empty.
test "acceptClientHello: excluded hybrid group is a key-exchange policy rejection" {
    const group: NamedGroup = .secp256r1_mlkem768;
    if (!capabilities.supportsHybridGroup(.client, group) or
        !capabilities.supportsHybridGroup(.server, .x25519_mlkem768))
    {
        return error.SkipZigTest;
    }
    var client_keys: KeyPairs = .initWithP256(
        try .generate(),
        try .generateDeterministic(.init(test_p256_seed_a)),
    );
    defer client_keys.secureZero();
    var hybrid_key: hybrid_kex.ClientKeyPair = try .generate(group);
    defer hybrid_key.deinit();
    var hybrid_public: [hybrid_kex.max_client_share_len]u8 = undefined;
    const share: client_hello.KemShare = .{
        .group = group,
        .data = try hybrid_key.publicKey(&client_keys, &hybrid_public),
    };
    var ch_buf: [2048]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_keys.x25519.public_key,
        .hybrid_groups = &.{group},
        .hybrid_share = share,
        .advertised_groups = &.{group},
        .key_share_groups = &.{group},
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{.x25519_mlkem768},
        .classical_groups = &.{},
    }, try testConfig(try .generate()));
    defer server.deinit();
    var record: [4096]u8 = undefined;
    var out: [512]u8 = undefined;
    try testing.expectError(
        error.KeyExchangePolicyRejected,
        acceptClientHelloMessageForTest(&server, ch, &record, &out),
    );
}

// RFC 8446 §4.2.7 — the null default still names P-384 without a P-384
// keypair, so this is an unusable share rather than a configured exclusion.
test "acceptClientHello: null default without P-384 keypair keeps UnsupportedKeyShare" {
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = .zero,
        .public_key_p384 = client_p384.public_key,
        .advertised_groups = &.{.secp384r1},
        .key_share_groups = &.{.secp384r1},
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = null,
    }, try testConfig(try .generate()));
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    try testing.expectError(
        error.UnsupportedKeyShare,
        acceptClientHelloMessageForTest(&server, ch, &record, &out),
    );
}

// RFC 8446 §4.2.7 and RFC 10024 §4.1 — direct initialization cannot bypass
// per-ClientHello validation by putting a hybrid codepoint in the classical list.
test "acceptClientHello: revalidates classical_groups without ServerConfig.validate" {
    const client_x25519: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_x25519.public_key, null, &.{});
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{.x25519_mlkem768},
    }, try testConfig(try .generate()));
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    try testing.expectError(
        error.InvalidClassicalPolicy,
        acceptClientHelloMessageForTest(&server, ch, &record, &out),
    );
}

// RFC 8446 §4.2.8 — a P-384-only server requests P-384 through HRR when the
// client advertises that group but shares only P-256.
test "acceptClientHello: P-384-only policy requests advertised P-384 with HRR" {
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = .zero,
        .public_key_p256 = client_p256.public_key,
        .public_key_p384 = client_p384.public_key,
        .advertised_groups = &.{ .secp256r1, .secp384r1 },
        .key_share_groups = &.{.secp256r1},
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{.secp384r1},
    }, try testConfigWithP384());
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    const hrr = try acceptClientHelloMessageForTest(&server, ch, &record, &out);
    try testing.expectEqual(NamedGroup.secp384r1, try helloRetryGroupForTest(hrr));
}

// RFC 8446 §4.2.8 — an excluded P-256 share does not cause refusal while an
// accepted, advertised P-384 group can still be requested through HRR.
test "acceptClientHello: configured HRR group wins over excluded P-256 share" {
    try skipOutsideDefaultFirstFlight();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = .zero,
        .public_key_p256 = client_p256.public_key,
        .public_key_p384 = client_p384.public_key,
        .advertised_groups = &.{ .secp256r1, .secp384r1 },
        .key_share_groups = &.{.secp256r1},
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{ .x25519, .secp384r1 },
    }, try testConfigWithP384());
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    const hrr = try acceptClientHelloMessageForTest(&server, ch, &record, &out);
    try testing.expectEqual(NamedGroup.secp384r1, try helloRetryGroupForTest(hrr));
}

// RFC 8446 §4.1.4, §4.2.8 — after the configured list drives HRR to P-384,
// ClientHello2 carries that share and the server completes ServerHello with it.
test "acceptClientHello: configured HRR completes ClientHello2 with P-384" {
    try skipOutsideDefaultFirstFlight();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    const advertised_groups = [_]NamedGroup{ .secp256r1, .secp384r1 };
    var ch1_buf: [768]u8 = undefined;
    const ch1 = try client_hello.encode(&ch1_buf, .{
        .random = .zero,
        .public_key = .zero,
        .public_key_p256 = client_p256.public_key,
        .public_key_p384 = client_p384.public_key,
        .advertised_groups = &advertised_groups,
        .key_share_groups = &.{.secp256r1},
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{ .x25519, .secp384r1 },
    }, try testConfigWithP384());
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    const hrr = try acceptClientHelloMessageForTest(&server, ch1, &record, &out);
    try testing.expectEqual(NamedGroup.secp384r1, try helloRetryGroupForTest(hrr));

    var ch2_buf: [768]u8 = undefined;
    const ch2 = (try client_hello.encodeRetry(&ch2_buf, .{
        .random = .zero,
        .x25519_public_key = .zero,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = .secp384r1,
        .advertised_groups = &advertised_groups,
    })).msg;
    const sh_record = try acceptClientHelloMessageForTest(&server, ch2, &record, &out);
    const header = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..header.length()]);
    try testing.expectEqual(NamedGroup.secp384r1, sh.key_share.group());
    try testing.expectEqual(NamedGroup.secp384r1, server.negotiatedGroup().?);
    try testing.expectEqual(State.wait_client_finished, server.state());
}

// RFC 8446 §4.2.7 — a P-256-only offer has no group accepted by a P-384-only
// server, so policy rejection is distinct from an unimplemented-group offer.
test "acceptClientHello: P-256-only ClientHello rejected by P-384-only policy" {
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = .zero,
        .public_key_p256 = client_p256.public_key,
        .advertised_groups = &.{.secp256r1},
        .key_share_groups = &.{.secp256r1},
    });
    var server: ServerHandshake = .init(.{
        .hybrid_groups = &.{},
        .classical_groups = &.{.secp384r1},
    }, try testConfigWithP384());
    defer server.deinit();
    var record: [1024]u8 = undefined;
    var out: [512]u8 = undefined;
    try testing.expectError(
        error.KeyExchangePolicyRejected,
        acceptClientHelloMessageForTest(&server, ch, &record, &out),
    );
    try testing.expectEqual(State.wait_ch, server.state());
}

// RFC 8446 §4.2.7 — the configured list, not ClientHello order, chooses among
// usable shares; reversing the server list reverses the selection.
test "acceptClientHello: classical_groups order chooses between two shares" {
    try skipOutsideDefaultFirstFlight();
    const client_x25519: x25519.KeyPair = try .generate();
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    var ch_buf: [768]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_x25519.public_key,
        .public_key_p384 = client_p384.public_key,
        .advertised_groups = &.{ .secp384r1, .x25519 },
        .key_share_groups = &.{ .secp384r1, .x25519 },
    });
    const Case = struct {
        preference: []const NamedGroup,
        expected: NamedGroup,
    };
    const cases = [_]Case{
        .{ .preference = &.{ .x25519, .secp384r1 }, .expected = .x25519 },
        .{ .preference = &.{ .secp384r1, .x25519 }, .expected = .secp384r1 },
    };
    for (cases) |case| {
        var server: ServerHandshake = .init(.{
            .hybrid_groups = &.{},
            .classical_groups = case.preference,
        }, try testConfigWithP384());
        defer server.deinit();
        var record: [1024]u8 = undefined;
        var out: [512]u8 = undefined;
        _ = try acceptClientHelloMessageForTest(&server, ch, &record, &out);
        try testing.expectEqual(case.expected, server.negotiatedGroup().?);
    }
}

// RFC 8446 §4.1.2 — after HelloRetryRequest, ClientHello2 may differ from
// ClientHello1 only in the explicitly permitted fields. SNI and ALPN are not
// among them, so either change is rejected with illegal_parameter.
test "acceptClientHello: rejects ClientHello2 with changed SNI or ALPN after HRR" {
    const Case = struct {
        ch1_sni: []const u8,
        ch2_sni: []const u8,
        ch1_alpn: root.AlpnProtocols,
        ch2_alpn: root.AlpnProtocols,
    };
    const cases = [_]Case{
        .{
            .ch1_sni = "one.example",
            .ch2_sni = "two.example",
            .ch1_alpn = &.{"h2"},
            .ch2_alpn = &.{"h2"},
        },
        .{
            .ch1_sni = "one.example",
            .ch2_sni = "one.example",
            .ch1_alpn = &.{"h2"},
            .ch2_alpn = &.{"http/1.1"},
        },
    };

    for (cases) |case| {
        const client_keypair: x25519.KeyPair = try .generate();
        var ch1_buf: [512]u8 = undefined;
        const ch1 = try encodeClientHelloForTest(
            &ch1_buf,
            client_keypair.public_key,
            case.ch1_sni,
            case.ch1_alpn,
        );
        patchClientHelloKeyShareGroup(@constCast(ch1), 0x6a6a);

        var ch1_record: [1024]u8 = undefined;
        const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
        ch1_header.write(ch1_record[0..frame.header_len]);
        @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);

        var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
        defer server.deinit();
        server.core.alpn = &.{ "h2", "http/1.1" };
        var out: [2048]u8 = undefined;
        _ = try server.acceptClientHello(ch1_record[0 .. frame.header_len + ch1.len], &out);
        try testing.expectEqualStrings("one.example", server.clientServerName().?);
        try testing.expectEqualStrings("h2", server.selectedAlpnProtocol().?);

        var ch2_buf: [512]u8 = undefined;
        const ch2 = try encodeClientHelloForTest(
            &ch2_buf,
            client_keypair.public_key,
            case.ch2_sni,
            case.ch2_alpn,
        );
        var ch2_record: [1024]u8 = undefined;
        const ch2_header: frame.Header = .init(.handshake, @intCast(ch2.len));
        ch2_header.write(ch2_record[0..frame.header_len]);
        @memcpy(ch2_record[frame.header_len..][0..ch2.len], ch2);

        try testing.expectError(
            error.IllegalParameter,
            server.acceptClientHello(ch2_record[0 .. frame.header_len + ch2.len], &out),
        );
        // Whole-record rollback (#242): the rejected ClientHello2 leaves the
        // accepted ClientHello1 retry state available for a valid retry.
        try testing.expectEqualStrings("one.example", server.clientServerName().?);
        try testing.expectEqualStrings("h2", server.selectedAlpnProtocol().?);
    }
}

// RFC 8446 §4.1.2, §4.2.10 — ClientHello2 MUST remove early_data because
// 0-RTT is not compatible with HelloRetryRequest.
test "acceptClientHello: rejects early_data in ClientHello2 after HRR" {
    const psk: [32]u8 = @splat(0x5a);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82 };
    const Lookup = struct {
        fn lookup(_: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            if (!mem.eql(u8, query.identity, &identity)) return false;
            out.* = .init(&psk, .aes_128_gcm_sha256);
            out.max_early_data_size = 16384;
            return true;
        }
    };

    const client_keypair: x25519.KeyPair = try .generate();
    var ch1_buf: [512]u8 = undefined;
    const ch1 = try encodeClientHelloForTest(&ch1_buf, client_keypair.public_key, null, &.{});
    patchClientHelloKeyShareGroup(ch1, 0x6a6a);
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);

    var lookup_context: u8 = 0;
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch1_record[0 .. frame.header_len + ch1.len], &out);
    try testing.expect(server.early_rx == null);

    var ch2_buf: [1024]u8 = undefined;
    const ch2_result = try encodeClientHelloWithPskForTest(
        &ch2_buf,
        client_keypair.public_key,
        null,
        &.{},
        .psk_dhe_ke,
        &identity,
        0,
        Sha256.digest_length,
        true,
    );
    const early = hkdf.HkdfSha256.pskEarlySecret(&psk);
    const binder_key = hkdf.HkdfSha256.resumptionBinderKey(early);
    const finished_key = hkdf.HkdfSha256.finishedKey(binder_key);
    var transcript_hash: hkdf.HkdfSha256.TranscriptHash = undefined;
    Sha256.hash(ch2_result.msg[0..ch2_result.prefix_len], &transcript_hash.data, .{});
    const binder = hkdf.HkdfSha256.binder(finished_key, &transcript_hash);
    @memcpy(ch2_result.msg[ch2_result.binder_offset..][0..binder.len], &binder);

    var ch2_record: [1536]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(ch2_result.msg.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..ch2_result.msg.len], ch2_result.msg);
    const ch2_record_slice = ch2_record[0 .. frame.header_len + ch2_result.msg.len];
    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(ch2_record_slice, &out),
    );
    try testing.expect(server.early_rx == null);
}

/// Test-only fixed-buffer harness for the RFC 8446 §4.1.2 PSK identity
/// continuity tests. Owns the ClientHello1 and HelloRetryRequest bytes so
/// ClientHello2 binders can be computed over the exact retry transcript
/// (§4.2.11.2: message_hash(ClientHello1) || HRR || Truncate(ClientHello2)).
const RetryPskHarness = struct {
    base: [4096]u8 = undefined,
    ch2_base: [4096]u8 = undefined,
    ch1_msg: [4096]u8 = undefined,
    ch2_msg: [4096]u8 = undefined,
    ch1_record: [4096]u8 = undefined,
    ch2_record: [4096]u8 = undefined,
    hrr_record: [512]u8 = undefined,
    out: [1024]u8 = undefined,
    ch1_len: usize = 0,
    hrr_len: usize = 0,

    fn encodeBase(buf: []u8, keypair: x25519.KeyPair) !client_hello.PskEncodeResult {
        // Identity "x" is a placeholder: clientHelloWithPskIdentities
        // replaces the whole pre_shared_key extension.
        return encodeClientHelloWithPskForTest(
            buf,
            keypair.public_key,
            null,
            &.{},
            .psk_dhe_ke,
            "x",
            0,
            Sha256.digest_length,
            false,
        );
    }

    /// Build a framed ClientHello1 whose pre_shared_key extension carries
    /// `offers` (plus `identities_slack` trailing bytes inside the identities
    /// vector, for malformed-input regressions) and whose key_share group is
    /// patched to `share_group` (0x6a6a GREASE forces HelloRetryRequest; the
    /// real group leaves a usable share). Retains the message for
    /// `ch1Msg()`.
    fn buildCh1Record(
        self: *RetryPskHarness,
        keypair: x25519.KeyPair,
        offers: []const TestPskOffer,
        identities_slack: usize,
        share_group: u16,
    ) ![]u8 {
        const base = try encodeBase(&self.base, keypair);
        const multi = try clientHelloWithPskIdentities(
            &self.ch1_msg,
            base.msg,
            offers,
            identities_slack,
        );
        patchClientHelloKeyShareGroup(self.ch1_msg[0..multi.msg.len], share_group);
        self.ch1_len = multi.msg.len;
        return handshakeRecord(&self.ch1_record, self.ch1_msg[0..self.ch1_len]);
    }

    /// Feed `server` a ClientHello1 with no usable key_share (GREASE group,
    /// so the server must HelloRetryRequest) and `offers` as its
    /// pre_shared_key identity list. Binders stay zero-filled: after an HRR
    /// the binder must be recomputed anyway (§4.1.2), so CH1 binder validity
    /// is irrelevant on this path.
    fn sendCh1(
        self: *RetryPskHarness,
        server: *ServerHandshake,
        keypair: x25519.KeyPair,
        offers: []const TestPskOffer,
    ) !void {
        const record = try self.buildCh1Record(keypair, offers, 0, 0x6a6a);
        const hrr = try server.acceptClientHello(record, &self.out);
        try testing.expectEqual(.wait_ch, server.state());
        const hrr_hdr = try frame.parseHeader(hrr);
        try testing.expectEqual(.handshake, hrr_hdr.content_type);
        self.hrr_len = hrr.len;
        @memcpy(self.hrr_record[0..hrr.len], hrr);
    }

    /// Build an unframed ClientHello2 with the same non-PSK fields as the
    /// harness ClientHello1, `offers` as its pre_shared_key identity list,
    /// and optionally `identities_slack` trailing bytes inside the
    /// identities vector (malformed-input regressions).
    fn buildCh2(
        self: *RetryPskHarness,
        keypair: x25519.KeyPair,
        offers: []const TestPskOffer,
        identities_slack: usize,
    ) !MultiPskClientHello {
        const base = try encodeBase(&self.ch2_base, keypair);
        const multi = try clientHelloWithPskIdentities(
            &self.ch2_msg,
            base.msg,
            offers,
            identities_slack,
        );
        return multi;
    }

    fn frameCh2(self: *RetryPskHarness, msg: []const u8) []u8 {
        return handshakeRecord(&self.ch2_record, msg);
    }

    fn ch1Msg(self: *const RetryPskHarness) []const u8 {
        return self.ch1_msg[0..self.ch1_len];
    }

    /// The HelloRetryRequest handshake message (record header stripped).
    fn hrrMsg(self: *const RetryPskHarness) []const u8 {
        return self.hrr_record[frame.header_len..self.hrr_len];
    }
};

fn handshakeRecord(out: []u8, msg: []const u8) []u8 {
    const header: frame.Header = .init(.handshake, @intCast(msg.len));
    header.write(out[0..frame.header_len]);
    @memcpy(out[frame.header_len..][0..msg.len], msg);
    return out[0 .. frame.header_len + msg.len];
}

const TestPskOffer = struct {
    identity: []const u8,
    obfuscated_ticket_age: u32 = 0,
    /// Binder entry length emitted for this offer. RFC 8446 §4.2.11.2: the
    /// binder is an HMAC over the transcript hash, so its length is the hash
    /// output of the PSK's cipher suite (32 SHA-256, 48 SHA-384).
    binder_len: u8 = Sha256.digest_length,
};

const MultiPskClientHello = struct {
    msg: []u8,
    /// Offset where the binders list begins: the binder transcript prefix
    /// is msg[0..binder_list_offset]. RFC 8446 §4.2.11.2.
    binder_list_offset: usize,
};

/// Test-only ClientHello builder for pre_shared_key offers carrying an
/// arbitrary identity list (the production encoder offers one identity).
/// Replaces the trailing pre_shared_key extension of a single-identity
/// `encodeWithPsk` message and patches the enclosing length fields
/// (handshake header u24, extensions block u16, ext_data u16). RFC 8446
/// §4.2.11: pre_shared_key is the last extension, so nothing after it moves.
/// Binders are emitted zero-filled with each offer's `binder_len`; the
/// caller patches them via `multiPskBinderOffset`. `identities_slack` appends
/// trailing bytes inside the identities vector (counted in its length, not
/// part of any entry) for malformed-input regressions.
fn clientHelloWithPskIdentities(
    out: []u8,
    base: []const u8,
    offers: []const TestPskOffer,
    identities_slack: usize,
) (error{ BufferTooShort, NoPskExtension } || client_hello.ParseError)!MultiPskClientHello {
    const parsed = try client_hello.parse(base, .{});
    const psk_ext = parsed.psk_ext orelse return error.NoPskExtension;
    // psk_ext points at ext_data; the 4-byte extension header precedes it.
    const ext_start = (@intFromPtr(psk_ext.ptr) - @intFromPtr(base.ptr)) - 4;

    var identities_len: usize = identities_slack;
    var binders_len: usize = 2;
    for (offers) |offer| {
        identities_len += 2 + offer.identity.len + 4;
        binders_len += 1 + offer.binder_len;
    }
    const ext_data_len: usize = 2 + identities_len + binders_len;
    const total: usize = ext_start + 4 + ext_data_len;
    if (out.len < total) return error.BufferTooShort;

    @memcpy(out[0..ext_start], base[0..ext_start]);
    var w: wiremod.Writer = .init(out[ext_start..]);
    w.appendAssumeCapacity(u16, 0x0029); // ExtensionType.pre_shared_key
    w.appendAssumeCapacity(u16, @intCast(ext_data_len));
    w.appendAssumeCapacity(u16, @intCast(identities_len));
    for (offers) |offer| {
        w.appendAssumeCapacity(u16, @intCast(offer.identity.len));
        w.appendSliceAssumeCapacity(offer.identity);
        w.appendAssumeCapacity(u32, offer.obfuscated_ticket_age);
    }
    const slack: [8]u8 = @splat(0);
    var slack_left = identities_slack;
    while (slack_left >= slack.len) : (slack_left -= slack.len) w.appendSliceAssumeCapacity(&slack);
    if (slack_left > 0) w.appendSliceAssumeCapacity(slack[0..slack_left]);
    const binder_list_offset = ext_start + w.end;
    w.appendAssumeCapacity(u16, @intCast(binders_len - 2));
    for (offers) |offer| {
        w.appendAssumeCapacity(u8, offer.binder_len);
        var binder: [48]u8 = @splat(0); // max binder length covers SHA-384
        w.appendSliceAssumeCapacity(binder[0..offer.binder_len]);
    }
    assert(w.end + ext_start == total);

    // Patch the enclosing lengths: pre_shared_key is the last extension.
    memx.writeInt(u24, out[1..4], @intCast(total - handshake_header_len));
    const ext_len_offset = clientHelloExtensionsLenOffset(out[0..total]);
    const ext_block_len = ext_start - (ext_len_offset + 2) + 4 + ext_data_len;
    memx.writeInt(u16, out[ext_len_offset..][0..2], @intCast(ext_block_len));
    return .{ .msg = out[0..total], .binder_list_offset = binder_list_offset };
}

/// Offset of offer `index`'s binder bytes in a MultiPskClientHello: the
/// binders list is a 2-byte list length, then per binder a 1-byte entry
/// length followed by the binder. RFC 8446 §4.2.11.
fn multiPskBinderOffset(
    hello: MultiPskClientHello,
    offers: []const TestPskOffer,
    index: usize,
) usize {
    var offset = hello.binder_list_offset + 2 + 1;
    for (offers[0..index]) |offer| offset += 1 + offer.binder_len;
    return offset;
}

/// SHA-256 PSK binder over the retry transcript: message_hash(ClientHello1)
/// || HelloRetryRequest || Truncate(ClientHello2). RFC 8446 §4.2.11.2,
/// §4.4.1. Mirrors verifyBinderSha's psk_dhe_ke/SHA-256 path.
fn retryTestBinderSha256(
    psk: []const u8,
    ch1_msg: []const u8,
    hrr_msg: []const u8,
    ch2_prefix: []const u8,
) [hkdf.HkdfSha256.prk_len]u8 {
    var ch1_hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(ch1_msg, &ch1_hash, .{});
    const synthetic = transcript_util.messageHashSynthetic(Sha256.digest_length, ch1_hash);
    var transcript: Sha256 = .init(.{});
    transcript.update(&synthetic);
    transcript.update(hrr_msg);
    transcript.update(ch2_prefix);
    const digest = transcript.peek();
    var th: hkdf.HkdfSha256.TranscriptHash = undefined;
    @memcpy(&th.data, &digest);
    const early = hkdf.HkdfSha256.pskEarlySecret(psk);
    const binder_key = hkdf.HkdfSha256.resumptionBinderKey(early);
    const fin_key = hkdf.HkdfSha256.finishedKey(binder_key);
    return hkdf.HkdfSha256.binder(fin_key, &th);
}

const RetryPskLookupEntry = struct {
    identity: []const u8,
    psk: []const u8,
    cipher_suite: CipherSuite,
};

const RetryPskTable = struct {
    entries: []const RetryPskLookupEntry,

    fn lookup(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
        const self: *RetryPskTable = @ptrCast(@alignCast(context));
        for (self.entries) |entry| {
            if (mem.eql(u8, entry.identity, query.identity)) {
                out.* = .init(entry.psk, entry.cipher_suite);
                return true;
            }
        }
        return false;
    }
};

// RFC 8446 §4.1.2 — after HelloRetryRequest, ClientHello2 may update PSK
// ages and binders and drop hash-incompatible identities, but MUST NOT
// replace an offered identity. The replacement identity here is known to
// the server and its binder is valid over the retry transcript, so without
// identity-continuity enforcement the server would accept and resume with
// the substituted PSK. Regression for #103.
test "acceptClientHello: rejects replaced PSK identity in ClientHello2 despite valid binder" {
    const psk_a: [32]u8 = @splat(0xa5);
    const psk_b: [32]u8 = @splat(0x5a);
    const identity_a = [_]u8{0x11};
    const identity_b = [_]u8{0x22};
    var table: RetryPskTable = .{ .entries = &.{
        .{
            .identity = &identity_a,
            .psk = &psk_a,
            .cipher_suite = .aes_128_gcm_sha256,
        },
        .{
            .identity = &identity_b,
            .psk = &psk_b,
            .cipher_suite = .aes_128_gcm_sha256,
        },
    } };
    const client_keypair: x25519.KeyPair = try .generate();

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supported_suites = &.{.aes_128_gcm_sha256};

    var harness: RetryPskHarness = .{};
    try harness.sendCh1(&server, client_keypair, &.{.{ .identity = &identity_a }});

    // ClientHello2 substitutes identity_b for identity_a, with a binder
    // psk_b computes correctly over the retry transcript.
    const offers = [_]TestPskOffer{.{ .identity = &identity_b }};
    const ch2 = try harness.buildCh2(client_keypair, &offers, 0);
    const binder = retryTestBinderSha256(
        &psk_b,
        harness.ch1Msg(),
        harness.hrrMsg(),
        ch2.msg[0..ch2.binder_list_offset],
    );
    @memcpy(harness.ch2_msg[multiPskBinderOffset(ch2, &offers, 0)..][0..binder.len], &binder);

    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out),
    );
    try testing.expectEqual(.wait_ch, server.state());
    try testing.expect(server.core.selectedPsk() == null);
}

// RFC 8446 §4.1.2 — ClientHello2's pre_shared_key identity list must be
// ClientHello1's in offer order: identities may not be added, reordered, or
// (for identities the server knows are hash-compatible with the HRR cipher
// suite) dropped. Binders are zero: the continuity check runs before binder
// verification, so these rejections are its own.
test "acceptClientHello: rejects added, reordered, or dropped PSK identities in CH2" {
    const psk_a: [32]u8 = @splat(0xa5);
    const psk_b: [32]u8 = @splat(0x5a);
    const identity_a = [_]u8{0x11};
    const identity_b = [_]u8{0x22};
    var table: RetryPskTable = .{ .entries = &.{
        .{
            .identity = &identity_a,
            .psk = &psk_a,
            .cipher_suite = .aes_128_gcm_sha256,
        },
        .{
            .identity = &identity_b,
            .psk = &psk_b,
            .cipher_suite = .aes_128_gcm_sha256,
        },
    } };
    const client_keypair: x25519.KeyPair = try .generate();

    const Case = struct {
        ch1: []const TestPskOffer,
        ch2: []const TestPskOffer,
    };
    const cases = [_]Case{
        // Addition: identity_b was never offered in ClientHello1.
        .{ .ch1 = &.{.{ .identity = &identity_a }}, .ch2 = &.{
            .{ .identity = &identity_a },
            .{ .identity = &identity_b },
        } },
        // Reorder: both identities retained, but out of offer order.
        .{ .ch1 = &.{
            .{ .identity = &identity_a },
            .{ .identity = &identity_b },
        }, .ch2 = &.{
            .{ .identity = &identity_b },
            .{ .identity = &identity_a },
        } },
        // Removal of a known hash-compatible identity: only incompatible
        // (or unresolvable) identities may be dropped.
        .{ .ch1 = &.{
            .{ .identity = &identity_a },
            .{ .identity = &identity_b },
        }, .ch2 = &.{.{ .identity = &identity_b }} },
    };

    for (cases) |case| {
        var server: ServerHandshake = .init(
            .{
                .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
            },
            .{
                .keypairs = try .init(try .generate()),
                .random = .zero,
            },
        );
        defer server.deinit();
        server.supported_suites = &.{.aes_128_gcm_sha256};

        var harness: RetryPskHarness = .{};
        try harness.sendCh1(&server, client_keypair, case.ch1);
        const ch2 = try harness.buildCh2(client_keypair, case.ch2, 0);
        try testing.expectError(
            error.IllegalParameter,
            server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out),
        );
    }
}

// RFC 8446 §4.1.2 — the permitted ClientHello2 pre_shared_key updates: the
// client may recompute obfuscated_ticket_age and binders, and may drop
// identities hash-incompatible with the HRR cipher suite — established by
// the lookup entry for known PSKs or by the binder length (§4.2.11.2: the
// binder length is the PSK's hash output) for unknown ones. Each case must
// still resume with the retained PSK.
test "acceptClientHello: accepts permitted ClientHello2 PSK updates after HRR" {
    const psk_compatible: [32]u8 = @splat(0x33);
    const psk_incompatible: [48]u8 = @splat(0x66);
    const identity_compatible = [_]u8{0x33};
    const identity_incompatible = [_]u8{0x66};
    const identity_unknown = [_]u8{0x99};
    var table: RetryPskTable = .{ .entries = &.{
        .{
            .identity = &identity_compatible,
            .psk = &psk_compatible,
            .cipher_suite = .aes_128_gcm_sha256,
        },
        .{
            .identity = &identity_incompatible,
            .psk = &psk_incompatible,
            .cipher_suite = .aes_256_gcm_sha384,
        },
    } };
    const client_keypair: x25519.KeyPair = try .generate();

    const Case = struct {
        ch1: []const TestPskOffer,
        ch2: []const TestPskOffer,
    };
    const cases = [_]Case{
        // Age/binder recomputation only: same identity, new age, binder
        // recomputed over the retry transcript.
        .{ .ch1 = &.{.{ .identity = &identity_compatible }}, .ch2 = &.{
            .{ .identity = &identity_compatible, .obfuscated_ticket_age = 0x11223344 },
        } },
        // Permitted removal: identity_incompatible resolves to a SHA-384
        // PSK (48-byte binder), incompatible with the HRR's AES-128/SHA-256
        // suite — the one removal §4.1.2 permits.
        .{ .ch1 = &.{
            .{ .identity = &identity_incompatible, .binder_len = 48 },
            .{ .identity = &identity_compatible },
        }, .ch2 = &.{.{ .identity = &identity_compatible }} },
        // Permitted removal: identity_unknown does not resolve in the
        // lookup, and its 48-byte binder (§4.2.11.2: binder length = the
        // PSK's hash output) claims a SHA-384 PSK — incompatible with the
        // HRR suite, so it may be dropped.
        .{ .ch1 = &.{
            .{ .identity = &identity_unknown, .binder_len = 48 },
            .{ .identity = &identity_compatible },
        }, .ch2 = &.{.{ .identity = &identity_compatible }} },
    };

    for (cases) |case| {
        var server: ServerHandshake = .init(
            .{
                .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
            },
            .{
                .keypairs = try .init(try .generate()),
                .random = .zero,
            },
        );
        defer server.deinit();
        server.supported_suites = &.{.aes_128_gcm_sha256};

        var harness: RetryPskHarness = .{};
        try harness.sendCh1(&server, client_keypair, case.ch1);
        const ch2 = try harness.buildCh2(client_keypair, case.ch2, 0);
        const binder = retryTestBinderSha256(
            &psk_compatible,
            harness.ch1Msg(),
            harness.hrrMsg(),
            ch2.msg[0..ch2.binder_list_offset],
        );
        @memcpy(harness.ch2_msg[multiPskBinderOffset(ch2, case.ch2, 0)..][0..binder.len], &binder);

        _ = try server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out);
        try testing.expectEqual(.wait_client_finished, server.state());
        try testing.expect(server.core.selectedPsk() != null);
        // The retained identity is index 0 in ClientHello2's offer list.
        try testing.expectEqual(@as(u16, 0), server.core.selectedPskIndex().?);
        try testing.expectEqual(.aes_128_gcm_sha256, server.core.selectedPsk().?.cipher_suite);
    }
}

// RFC 8446 §4.1.2 — identity continuity across a HelloRetryRequest requires
// retaining ClientHello1's offered identities, and the engine's retention is
// a fixed-capacity, allocation-free structure. A ClientHello1 offering more
// identities than `max_retry_psk_identities` is therefore rejected with
// TooManyPskIdentities before the HelloRetryRequest is emitted — an explicit
// documented admission bound, not a silent claim of support beyond it. The
// bound applies only when a retry is actually needed: with a usable key_share
// the server never retains CH1 identities and any count is fine.
test "acceptClientHello: bounded PSK identity admission before HelloRetryRequest" {
    const client_keypair: x25519.KeyPair = try .generate();
    var identities: [max_retry_psk_identities + 1]TestPskOffer = undefined;
    for (&identities, 0..) |*offer, i| {
        // One-byte distinct opaque identities, all unknown to this server
        // (no psk_lookup configured).
        offer.* = .{ .identity = &([_]u8{@intCast(i + 1)}) };
    }

    // No usable key_share: the server would have to retain all 9 identities
    // across the retry, exceeding the fixed capacity — reject before the HRR.
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var harness: RetryPskHarness = .{};
    const ch1_record = try harness.buildCh1Record(client_keypair, &identities, 0, 0x6a6a);
    try testing.expectError(
        error.TooManyPskIdentities,
        server.acceptClientHello(ch1_record, &harness.out),
    );
    try testing.expectEqual(.wait_ch, server.state());

    // Usable key_share: no retry, no retention — the same offer count is
    // fine and the handshake proceeds (no PSK selected, full DHE).
    var server2: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server2.deinit();
    const ch1_usable = try harness.buildCh1Record(
        client_keypair,
        &identities,
        0,
        @backingInt(firstFlightGroupForTest()),
    );
    _ = try server2.acceptClientHello(ch1_usable, &harness.out);
    try testing.expectEqual(.wait_client_finished, server2.state());
    try testing.expect(server2.core.selectedPsk() == null);
}

// RFC 8446 §4.1.2, §4.2.11.2 — an identity the server's PskLookup cannot
// resolve is not automatically removable: the offered binder length is the
// hash output of the PSK's cipher suite, so an unknown identity whose binder
// length matches the HelloRetryRequest suite's hash claims compatibility and
// must be retained in ClientHello2 just like a lookup-resolved one.
test "acceptClientHello: rejects removal of an unknown identity whose binder claims the HRR hash" {
    const psk_compatible: [32]u8 = @splat(0x33);
    const identity_compatible = [_]u8{0x33};
    const identity_unknown = [_]u8{0x99};
    // The lookup resolves only identity_compatible; identity_unknown is
    // offered with a 32-byte binder, i.e. claiming a SHA-256 PSK.
    var table: RetryPskTable = .{ .entries = &.{
        .{
            .identity = &identity_compatible,
            .psk = &psk_compatible,
            .cipher_suite = .aes_128_gcm_sha256,
        },
    } };
    const client_keypair: x25519.KeyPair = try .generate();

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supported_suites = &.{.aes_128_gcm_sha256};

    var harness: RetryPskHarness = .{};
    try harness.sendCh1(&server, client_keypair, &.{
        .{ .identity = &identity_unknown },
        .{ .identity = &identity_compatible },
    });
    const offers = [_]TestPskOffer{.{ .identity = &identity_compatible }};
    const ch2 = try harness.buildCh2(client_keypair, &offers, 0);
    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out),
    );
}

// RFC 8446 §4.2.11 — the identities vector must contain whole PskIdentity
// entries. A trailing slack byte is malformed, and the regression it guards
// is the #103-review P0/P1 usize-underflow: the entry-header read was
// bounds-checked against the whole ext_data (binders included), so the slack
// byte let it read past the identities-vector end and the
// `vector_end - pos` bounds check underflowed. Wire-reachable from both new
// call sites (HRR-time identity capture) — red run: integer-overflow panic.
test "acceptClientHello: HRR path rejects a slack-byte identities vector in CH1" {
    const client_keypair: x25519.KeyPair = try .generate();
    // No psk_lookup: PSK selection is skipped, so the malformed vector first
    // reaches the HRR-time identity capture.
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var harness: RetryPskHarness = .{};
    const ch1_record = try harness.buildCh1Record(
        client_keypair,
        &.{.{ .identity = "a" }},
        1,
        0x6a6a,
    );
    try testing.expectError(
        error.UnexpectedEof,
        server.acceptClientHello(ch1_record, &harness.out),
    );
    try testing.expectEqual(.wait_ch, server.state());
}

// RFC 8446 §4.2.11 — same slack-byte malformation, but in ClientHello2,
// where the identity-continuity check is the first consumer of the
// identities vector. Red run: integer-overflow panic in the continuity
// iterator.
test "acceptClientHello: HRR path rejects a slack-byte identities vector in CH2" {
    const client_keypair: x25519.KeyPair = try .generate();
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var harness: RetryPskHarness = .{};
    try harness.sendCh1(&server, client_keypair, &.{.{ .identity = "a" }});
    const offers = [_]TestPskOffer{.{ .identity = "a" }};
    const ch2 = try harness.buildCh2(client_keypair, &offers, 1);
    try testing.expectError(
        error.UnexpectedEof,
        server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out),
    );
}

// RFC 8446 §4.2.11 — same slack-byte malformation on the ordinary (no-HRR)
// PSK selection path: selectPskWithTranscript walks the identities vector on
// every ClientHello offering pre_shared_key when a psk_lookup is configured.
// The identity is unknown to the lookup so iteration continues into the
// slack byte. Red run: integer-overflow panic (the #103-review P1 sibling
// underflow, pre-existing on the default resumption path).
test "acceptClientHello: PSK selection rejects a slack-byte identities vector" {
    const client_keypair: x25519.KeyPair = try .generate();
    // Empty table: the lookup resolves nothing, so the walk reaches the
    // slack byte instead of returning on a verified binder.
    var table: RetryPskTable = .{ .entries = &.{} };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var harness: RetryPskHarness = .{};
    const ch1_record = try harness.buildCh1Record(
        client_keypair,
        &.{.{ .identity = "a" }},
        1,
        @backingInt(firstFlightGroupForTest()),
    );
    try testing.expectError(
        error.UnexpectedEof,
        server.acceptClientHello(ch1_record, &harness.out),
    );
}

// RFC 8446 §4.1.4 — ClientHello2 must contain a key share for the group named
// by the HelloRetryRequest.
test "acceptClientHello: rejects ClientHello2 that ignores HRR selected group" {
    const client_keypair: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    const first_group = firstFlightGroupForTest();
    var ch1_buf: [768]u8 = undefined;
    const ch1 = (try client_hello.encodeRetry(&ch1_buf, .{
        .random = .zero,
        .x25519_public_key = client_keypair.public_key,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = first_group,
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    patchClientHelloKeyShareGroup(ch1, 0x6a6a);
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch1_record[0 .. frame.header_len + ch1.len], &out);

    const wrong_group: NamedGroup = if (first_group == .x25519) .secp256r1 else .secp384r1;
    var ch2_buf: [768]u8 = undefined;
    const ch2 = (try client_hello.encodeRetry(&ch2_buf, .{
        .random = .zero,
        .x25519_public_key = client_keypair.public_key,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = wrong_group,
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    var ch2_record: [1024]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(ch2.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..ch2.len], ch2);

    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(ch2_record[0 .. frame.header_len + ch2.len], &out),
    );
}

// RFC 8446 §4.1.4 — ClientHello2 key_share must contain exactly one
// KeyShareEntry matching the group selected by HelloRetryRequest.
test "acceptClientHello: rejects ClientHello2 with extra key share" {
    const client_keypair: x25519.KeyPair = try .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    var ch1_buf: [768]u8 = undefined;
    const ch1 = (try client_hello.encodeRetry(&ch1_buf, .{
        .random = .zero,
        .x25519_public_key = client_keypair.public_key,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = firstFlightGroupForTest(),
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    patchClientHelloKeyShareGroup(ch1, 0x6a6a);
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch1_record[0 .. frame.header_len + ch1.len], &out);

    var ch2_buf: [1024]u8 = undefined;
    const ch2 = try client_hello.encode(&ch2_buf, .{
        .random = .zero,
        .public_key = client_keypair.public_key,
        .public_key_p256 = client_p256.public_key,
        .public_key_p384 = client_p384.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    var ch2_record: [1536]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(ch2.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..ch2.len], ch2);

    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(ch2_record[0 .. frame.header_len + ch2.len], &out),
    );
}

test "acceptClientHello: HRR sends at most one compatibility ChangeCipherSpec" {
    const client_keypair: x25519.KeyPair = try .generate();
    const session_id: [4]u8 = .{ 0xa0, 0xa1, 0xa2, 0xa3 };
    var ch1_buf: [512]u8 = undefined;
    const ch1 = try encodeClientHelloForTest(&ch1_buf, client_keypair.public_key, null, &.{});
    var compat_ch1_buf: [544]u8 = undefined;
    const compat_ch1 = compatibilityClientHello(&compat_ch1_buf, ch1, &session_id);
    var hrr_ch1_buf: [544]u8 = undefined;
    const hrr_ch1 = clientHelloWithKeyShareGroup(
        &hrr_ch1_buf,
        compat_ch1,
        0x6a6a,
    );
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(hrr_ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..hrr_ch1.len], hrr_ch1);

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var hrr_out: [256]u8 = undefined;
    const hrr_record = try server.acceptClientHello(
        ch1_record[0 .. frame.header_len + hrr_ch1.len],
        &hrr_out,
    );
    try testing.expectEqual(.wait_ch, server.state());
    try testing.expect(!server.needsServerFlight());

    const hrr_hdr = try frame.parseHeader(hrr_record);
    try testing.expectEqual(.handshake, hrr_hdr.content_type);
    const hrr = try server_hello.parseHelloRetryRequestWithSessionIdEcho(
        hrr_record[frame.header_len..][0..hrr_hdr.length()],
        &session_id,
    );
    try testing.expectEqual(firstFlightGroupForTest(), hrr.selected_group.?);
    const hrr_ccs_offset = frame.header_len + @as(usize, hrr_hdr.length());
    try testing.expectEqual(hrr_ccs_offset + compatibility_ccs_len, hrr_record.len);

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectEqual(Event.none, try server.handleRecord(&ccs, &hrr_out));

    var ch2_record: [1024]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(compat_ch1.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..compat_ch1.len], compat_ch1);
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch2_record[0 .. frame.header_len + compat_ch1.len],
        &sh_out,
    );
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expect(server.needsServerFlight());
    const sh_hdr = try frame.parseHeader(sh_record);
    try testing.expectEqual(.handshake, sh_hdr.content_type);
    _ = try server_hello.parseWithSessionIdEcho(
        sh_record[frame.header_len..][0..sh_hdr.length()],
        &session_id,
    );
    // RFC 8446 Appendix D.4 — the server sends at most one compatibility CCS;
    // this path sent it after HRR, so ServerHello carries no second CCS.
    try testing.expectEqual(frame.header_len + @as(usize, sh_hdr.length()), sh_record.len);
}

test "acceptClientHello: emits compatibility ChangeCipherSpec for non-empty legacy_session_id" {
    const client_keypair: x25519.KeyPair = try .generate();
    const session_id: [4]u8 = .{ 0xa0, 0xa1, 0xa2, 0xa3 };
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var compat_ch_buf: [544]u8 = undefined;
    const compat_ch = compatibilityClientHello(&compat_ch_buf, ch, &session_id);

    var record: [1024]u8 = undefined;
    const record_header: frame.Header = .init(.handshake, @intCast(compat_ch.len));
    record_header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..compat_ch.len], compat_ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    const written = try hs.acceptClientHello(
        record[0 .. frame.header_len + compat_ch.len],
        &out,
    );

    const sh_hdr = try frame.parseHeader(written);
    try testing.expectEqual(.handshake, sh_hdr.content_type);
    const ccs_offset = frame.header_len + @as(usize, sh_hdr.length());
    try testing.expectEqual(ccs_offset + compatibility_ccs_len, written.len);
    _ = try server_hello.parseWithSessionIdEcho(
        written[frame.header_len..][0..sh_hdr.length()],
        &session_id,
    );

    const ccs = written[ccs_offset..];
    const ccs_hdr = try frame.parseHeader(ccs);
    try testing.expectEqual(.change_cipher_spec, ccs_hdr.content_type);
    try testing.expectEqual(@as(u16, 1), ccs_hdr.length());
    try testing.expectEqual(@as(u8, 0x01), ccs[frame.header_len]);
}

// RFC 8446 §4.3.2-§4.4.4 — the test flight is the real authenticated one: the
// client decrypts EncryptedExtensions, Certificate and CertificateVerify, then
// verifies Finished against the transcript those messages built.
test "sendTestFlight: client decrypts the authenticated flight and Finished" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{"h2"},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server_config = try testConfig(server_keypair);
    server_config.keypairs.p256 = try .generateDeterministic(.init(@splat(0x54)));
    var server: ServerHandshake = .init(.{}, server_config);
    defer server.deinit();
    server.core.alpn = &.{"h2"};
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.alpn = &.{"h2"};
    injectClientHelloForTest(&client, ch);
    try client.processServerHello(sh_record[frame.header_len..]);

    var flight_out: [1024]u8 = undefined;
    const flight_record = try sendTestFlight(&server, &flight_out);
    const dec = try client.rx.decrypt(flight_out[0..flight_record.len]);
    try testing.expectEqual(.handshake, dec.content_type);

    var hr: HandshakeReader = .init(dec.content);
    const ee = (try hr.next()).?;
    try testing.expectEqual(.encrypted_extensions, ee.type);
    const parsed_ee = try encrypted_extensions.parse(ee.raw, &.{"h2"}, .{});
    try testing.expectEqualStrings("h2", parsed_ee.alpn_protocol.?);
    var transcript: Sha256 = .init(.{});
    transcript.update(ch);
    transcript.update(sh_record[frame.header_len..]);
    transcript.update(ee.raw);

    const cert = (try hr.next()).?;
    try testing.expectEqual(.certificate, cert.type);
    // RFC 8446 §4.4.2 — the leaf is the first entry of the list, verbatim.
    try testing.expect(mem.find(u8, cert.raw, serverEcdsaCertDer()) != null);
    transcript.update(cert.raw);

    const cv = (try hr.next()).?;
    try testing.expectEqual(.certificate_verify, cv.type);
    transcript.update(cv.raw);

    const fin = (try hr.next()).?;
    try testing.expectEqual(.finished, fin.type);
    const th = transcript.peek();
    switch (server.core.suite) {
        .sha256 => |*s| {
            var finished_key = s.serverFinishedKey();
            defer finished_key.secureZero();
            try finished.verify(Sha256, fin.raw, &finished_key.data, &th);
        },
        .sha384 => unreachable,
        else => unreachable,
    }
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());
}

// RFC 8446 §4.3-§4.4 — configured server flight is emitted exactly once and
// remains protected by the pending-write latch.
test "sendServerFlight: credentials and pending write are enforced" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server_without_credentials: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server_without_credentials.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server_without_credentials.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var flight_out: [4096]u8 = undefined;
    try testing.expectError(
        error.MissingServerCredentials,
        server_without_credentials.sendServerFlight(&flight_out),
    );

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    try setScenarioCredentials(&server, &.{serverEcdsaCertDer()}, signer.signer());
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    server.pending_write.mark();
    try testing.expectError(error.PendingWrite, server.sendServerFlight(&flight_out));
    server.completeWrite();

    const flight_record = (try server.sendServerFlight(&flight_out)).?;
    try testing.expect(flight_record.len > frame.header_len);
    try testing.expectError(error.PendingWrite, server.sendServerFlight(&flight_out));
    server.completeWrite();
    try testing.expectEqual(
        @as(?[]const u8, null),
        try server.sendServerFlight(&flight_out),
    );
}

// RFC 8446 §4.4.4, §5.2 — if server-flight record encryption fails, the peer
// never observes Finished. The entire core transition and write epoch roll
// back, so a caller with adequate storage can retry the same flight (#242).
test "sendServerFlight: encryption failure rolls back the whole flight" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [2048]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    try setScenarioCredentials(&server, &.{serverEcdsaCertDer()}, signer_api);
    var server_sh: [2048]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_sh);
    try client.processServerHello(sh_record[frame.header_len..]);

    // The certificate makes the encoded flight larger than one record header,
    // so encryption cannot fit while flight assembly itself still succeeds.
    var plaintext: [4096]u8 = undefined;
    var full_out: [4096]u8 = undefined;
    try testing.expectError(
        error.BufferTooShort,
        sendChainScenario(
            &server,
            .init(&.{serverEcdsaCertDer()}),
            signer_api,
            &plaintext,
            full_out[0..frame.header_len],
        ),
    );
    try testing.expect(server.core.state() == .wait_flight);
    try testing.expectEqual(@as(u64, 0), server.tx.seq);
    try testing.expect(server.needsServerFlight());

    const flight = (try server.sendServerFlight(&full_out)).?;
    server.completeWrite();
    const event = try client.handleRecord(full_out[0..flight.len], &client_out);
    try testing.expect(event == .write);
    try testing.expect(client.isConnected());
}

// RFC 8446 §4.4.4, §5.2 — a validly encrypted Finished with bad verify_data
// must not consume the handshake RX epoch. Rolling back the whole record lets
// the caller retry the peer's valid Finished without a sequence mismatch (#242).
test "handleRecord: bad client Finished rolls back the whole record" {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(.init(&.{serverEcdsaCertDer()}), signer.signer()) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    const hello = try client.start(&client_out);
    client.completeWrite();
    const server_hello_record = try server.acceptClientHello(hello, &server_out);
    try client.processServerHello(server_hello_record[frame.header_len..]);
    const flight = (try server.sendServerFlight(&server_out)).?;
    server.completeWrite();
    var client_hs_tx = try peer_layer.fromClientTx(&client);
    defer client_hs_tx.deinit();
    var finished_wire: [256]u8 = undefined;
    const event = try client.handleRecord(server_out[0..flight.len], &finished_wire);
    const valid = switch (event) {
        .write => |bytes| bytes,
        else => return error.UnexpectedClientEvent,
    };
    var valid_copy: [256]u8 = undefined;
    @memcpy(valid_copy[0..valid.len], valid);

    var bad_message: [4 + Sha256.digest_length]u8 = @splat(0);
    bad_message[0] = @backingInt(HandshakeType.finished);
    bad_message[3] = Sha256.digest_length;
    var bad_wire: [256]u8 = undefined;
    const bad = try client_hs_tx.encrypt(.handshake, &bad_message, &bad_wire);
    try testing.expectError(
        error.InvalidVerifyData,
        server.handleRecord(bad, &server_out),
    );
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expectEqual(@as(u64, 0), server.rx.seq);

    try testing.expectEqual(
        Event.none,
        try server.handleRecord(valid_copy[0..valid.len], &server_out),
    );
    try testing.expect(server.isConnected());
    try testing.expectEqual(@as(u64, 0), server.rx.seq);
}

test "sendServerFlight: client decrypts authenticated server flight" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{"h2"},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    server.core.alpn = &.{"h2"};
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{testCertDer()},
        signer_api,
        &plaintext,
        &flight_out,
    );
    try testing.expect(server.core.state() != .wait_flight);
    try testing.expectEqual(
        @as(?[]const u8, null),
        try server.sendServerFlight(&flight_out),
    );

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.alpn = &.{"h2"};
    injectClientHelloForTest(&client, ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    const dec = try client.rx.decrypt(flight_out[0..flight_record.len]);
    try testing.expectEqual(.handshake, dec.content_type);

    var hr: HandshakeReader = .init(dec.content);
    try testing.expectEqual(.encrypted_extensions, (try hr.next()).?.type);
    try testing.expectEqual(.certificate, (try hr.next()).?.type);
    try testing.expectEqual(.certificate_verify, (try hr.next()).?.type);
    try testing.expectEqual(.finished, (try hr.next()).?.type);
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());
}

// RFC 8446 §4.3.2 — when client authentication is configured, the server's
// authenticated flight sends CertificateRequest between EncryptedExtensions
// and Certificate.
test "sendServerFlight: optional client auth sends CertificateRequest" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(
        .{
            .client_auth = .optional,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
        },
    );
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{testCertDer()},
        signer.signer(),
        &plaintext,
        &flight_out,
    );

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    injectClientHelloForTest(&client, ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    const dec = try client.rx.decrypt(flight_out[0..flight_record.len]);

    var hr: HandshakeReader = .init(dec.content);
    try testing.expectEqual(.encrypted_extensions, (try hr.next()).?.type);
    const cr = (try hr.next()).?;
    try testing.expectEqual(.certificate_request, cr.type);
    _ = try certificate_request.parse(cr.raw);
    try testing.expectEqual(.certificate, (try hr.next()).?.type);
    try testing.expectEqual(.certificate_verify, (try hr.next()).?.type);
    try testing.expectEqual(.finished, (try hr.next()).?.type);
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());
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

fn expectHandshakeSecretsZero(server: *const ServerHandshake) !void {
    switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| {
            try testing.expect(mem.allEqual(u8, &s.clientHandshakeSecret().data, 0));
            try testing.expect(mem.allEqual(u8, &s.serverHandshakeSecret().data, 0));
        },
        else => unreachable,
    }
}

fn connectedTestServer() !ServerHandshake {
    return connectedTestServerConfigure(null);
}

/// `recognized_suite`, when set, replaces the offered vector with unknown
/// code points around that suite before acceptance.
fn connectedTestServerConfigure(recognized_suite: ?CipherSuite) !ServerHandshake {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    if (recognized_suite != null) patchClientHelloCipherSuites(ch, recognized_suite);
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    errdefer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| blk: {
            var client_finished_key = s.clientFinishedKey();
            defer client_finished_key.secureZero();
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, fin, &fin_wire);
    try server.processClientFinished(fin_wire[0..fin_record.len]);
    try expectHandshakeSecretsZero(&server);
    return server;
}

test "traffic secrets: server retains handshake and application secrets on request" {
    var store: traffic_secrets.TrafficSecrets = .init();
    defer store.secureZero();

    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var config = try testConfig(server_keypair);
    config.traffic_secrets = &store;
    var server: ServerHandshake = .init(.{}, config);

    // Without a request the accessor refuses rather than answering zeros.
    var unrequested: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer unrequested.deinit();
    try testing.expectError(error.NotRetained, unrequested.trafficSecrets());

    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    const after_ch = try server.trafficSecrets();
    try testing.expect(after_ch.client_handshake != null);
    try testing.expect(after_ch.server_handshake != null);
    try testing.expect(after_ch.client_application == null);
    try testing.expectEqual(@as(u8, 32), after_ch.len);

    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);
    try testing.expect((try server.trafficSecrets()).server_application != null);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| blk: {
            var client_finished_key = s.clientFinishedKey();
            defer client_finished_key.secureZero();
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, fin, &fin_wire);
    try server.processClientFinished(fin_wire[0..fin_record.len]);

    const done = try server.trafficSecrets();
    try testing.expect(done.client_application != null);
    try testing.expect(done.server_application != null);

    // Lent memory is never wiped by the engine.
    server.deinit();
    try testing.expect(store.client_application != null);
}

/// A deterministic server that has sent its flight and awaits the client
/// Finished, with traffic-secret retention optionally enabled.
fn awaitingClientFinishedServer(
    keep: ?*traffic_secrets.TrafficSecrets,
) !ServerHandshake {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var config = try testConfig(server_keypair);
    config.traffic_secrets = keep;
    var server: ServerHandshake = .init(.{}, config);
    errdefer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);
    return server;
}

test "processClientFinishedMessage: the bare entry reaches the same state" {
    var record_store: traffic_secrets.TrafficSecrets = .init();
    defer record_store.secureZero();
    var message_store: traffic_secrets.TrafficSecrets = .init();
    defer message_store.secureZero();

    var by_record = try awaitingClientFinishedServer(&record_store);
    defer by_record.deinit();
    var by_message = try awaitingClientFinishedServer(&message_store);
    defer by_message.deinit();

    // One client Finished, built from the shared deterministic transcript.
    var fin_plain: [64]u8 = undefined;
    const fin = switch (by_record.core.suite) {
        inline .sha256, .sha384 => |*arm| blk: {
            var client_finished_key = arm.clientFinishedKey();
            defer client_finished_key.secureZero();
            const th = arm.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(arm.transcript),
                &fin_plain,
                &client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    var client_tx = try peer_layer.fromServerRx(&by_record);
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, fin, &fin_wire);

    try by_record.processClientFinished(fin_wire[0..fin_record.len]);
    try by_message.processClientFinishedMessage(fin);

    // Both entries are the same state machine: identical negotiated state and
    // identical application traffic secrets.
    try testing.expect(by_record.isConnected());
    try testing.expect(by_message.isConnected());
    try testing.expectEqual(by_record.cipherSuite(), by_message.cipherSuite());
    const record_secrets = try by_record.trafficSecrets();
    const message_secrets = try by_message.trafficSecrets();
    try testing.expectEqualSlices(
        u8,
        record_secrets.client_application.?.bytes(),
        message_secrets.client_application.?.bytes(),
    );
    try testing.expectEqualSlices(
        u8,
        record_secrets.server_application.?.bytes(),
        message_secrets.server_application.?.bytes(),
    );
}

/// Same as connectedTestServer, but negotiating TLS_AES_256_GCM_SHA384: the
/// offered vector keeps its length and carries one recognized SHA-384 suite
/// plus unknown code points the server ignores (RFC 8446 §4.1.2, §9.3).
fn connectedTestServerSha384() !ServerHandshake {
    return connectedTestServerConfigure(.aes_256_gcm_sha384);
}

const ConnectedTestPair = struct {
    client: ClientHandshake,
    server: ServerHandshake,
};

// The positive path: both sides send an opaque extension, both require it, and
// both read what the other sent. This is the shape QUIC transport parameters
// will use; tls never looks inside the bytes.
test "extras: both directions carry an opaque extension end to end" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    const client_bytes = [_]u8{ 0xc1, 0xc2, 0xc3 };
    const server_bytes = [_]u8{ 0x51, 0x52 };

    var client_slots: [4]extension_type.ExtraExtension = undefined;
    var server_slots: [4]extension_type.ExtraExtension = undefined;
    var client_sink: encrypted_extensions.ExtensionSink = .init(&client_slots);
    var server_sink: encrypted_extensions.ExtensionSink = .init(&server_slots);

    const client_extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &client_bytes },
    };
    const server_extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &server_bytes },
    };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .extra_extensions = &client_extras,
        .required_extensions = &.{0x0039},
        .peer_extensions = &client_sink,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [2048]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server_config = try testConfig(server_keypair);
    server_config.required_extensions = &.{0x0039};
    server_config.extra_extensions = &server_extras;
    server_config.peer_extensions = &server_sink;

    var server: ServerHandshake = .init(.{}, server_config);
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);

    // The server saw the client's bytes, verbatim.
    try testing.expectEqual(@as(usize, 1), server_sink.slice().len);
    try testing.expectEqualSlices(u8, &client_bytes, server_sink.slice()[0].data);

    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);

    // And the client saw the server's.
    try testing.expectEqual(@as(usize, 1), client_sink.slice().len);
    try testing.expectEqualSlices(u8, &server_bytes, client_sink.slice()[0].data);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
}

// A server that requires an extension the ClientHello omits fails with the
// type named, so the caller can say which extension was missing rather than
// logging a generic protocol error. The peer would see `missing_extension`.
test "required extension: a server that requires one refuses a ClientHello without it" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x91)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x92)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var config = try testConfig(server_keypair);
    config.required_extensions = &.{0x0039};
    var server: ServerHandshake = .init(.{}, config);
    defer server.deinit();

    var out: [2048]u8 = undefined;
    try testing.expectError(
        error.MissingRequiredExtension,
        server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &out),
    );
    try testing.expectEqual(@as(u16, 0x0039), server.missingExtension());
}

// The client side of the same rule: the server's EncryptedExtensions must carry
// what this client required.
test "required extension: a client that requires one rejects a server that omits it" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .required_extensions = &.{0x0039},
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [2048]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );

    try testing.expectError(
        error.MissingRequiredExtension,
        client.handleRecord(server_out[0..flight_record.len], &client_out),
    );
    try testing.expectEqual(@as(u16, 0x0039), client.missingExtension());
}

// RFC 8446 §7.5 — neither record adapter exports before the handshake connects.
test "exportKeyingMaterial: record adapters reject before connection" {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var out: [32]u8 = undefined;
    try testing.expectError(
        error.NotConnected,
        client.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &out),
    );
    try testing.expectError(
        error.NotConnected,
        server.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &out),
    );
}

fn connectedTestPair() !ConnectedTestPair {
    return connectedTestPairWithRecordLimit(null, null);
}

fn connectedTestPairWithRecordLimit(
    client_limit: ?u16,
    server_limit: ?u16,
) !ConnectedTestPair {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .record_size_limit = client_limit,
    });
    errdefer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [2048]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{ .record_size_limit = server_limit },
        try testConfig(server_keypair),
    );
    errdefer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    try expectFlightRecordSizeLimit(&client, flight_record, client_limit, server_limit);
    const client_finished = try clientAcceptServerFlight(
        &client,
        flight_record,
        &client_out,
        client_limit,
    );
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try expectHandshakeSecretsZero(&server);
    return .{ .client = client, .server = server };
}

fn expectFlightRecordSizeLimit(
    client: *ClientHandshake,
    flight: []const u8,
    client_limit: ?u16,
    server_limit: ?u16,
) !void {
    var peer = try peer_layer.fromClientRx(client);
    defer peer.deinit();
    var wire: [4096]u8 = undefined;
    @memcpy(wire[0..flight.len], flight);
    const decrypted = try peer.decrypt(wire[0..flight.len]);
    var reader: HandshakeReader = .init(decrypted.content);
    const ee = (try reader.next()) orelse return error.MissingEncryptedExtensions;
    const parsed = try encrypted_extensions.parse(ee.raw, &.{}, .{
        .offered_extensions = client.core.offered,
    });
    const expected = if (client_limit != null) server_limit else null;
    try testing.expectEqual(expected, parsed.record_size_limit);
}

fn expectProtectedRecordLimit(records: []const u8, limit: u16) !u32 {
    var rest = records;
    var count: u32 = 0;
    while (rest.len != 0) {
        const header = try frame.parseHeader(rest);
        const record_len = frame.header_len + @as(usize, header.length());
        if (rest.len < record_len) return error.IncompleteRecord;
        if (header.content_type == .application_data) {
            try testing.expect(header.length() > aead.tag_len);
            try testing.expect(header.length() - aead.tag_len <= limit);
        }
        count += 1;
        rest = rest[record_len..];
    }
    return count;
}

fn clientAcceptServerFlight(
    client: *ClientHandshake,
    flight: []const u8,
    out: []u8,
    record_limit: ?u16,
) ![]const u8 {
    if (record_limit) |limit| _ = try expectProtectedRecordLimit(flight, limit);
    var rest = flight;
    while (rest.len != 0) {
        const header = try frame.parseHeader(rest);
        const record_len = frame.header_len + @as(usize, header.length());
        const event = try client.handleRecord(@constCast(rest[0..record_len]), out);
        if (event == .write) {
            if (record_len != rest.len) return error.UnexpectedMessage;
            return event.write;
        }
        rest = rest[record_len..];
    }
    return error.MissingClientFinished;
}

// RFC 8449 §4 — a mutually configured limit appears in EncryptedExtensions;
// the largest legal application fragment is one byte below the inner limit.
// Oversize input fails identically before and after EstablishedSession moves.
test "record_size_limit: negotiated inbound enforcement survives extraction" {
    const Extraction = enum { handshake, established };
    inline for (.{ Extraction.handshake, Extraction.established }) |mode| {
        var pair = try connectedTestPairWithRecordLimit(16385, 8165);
        defer pair.client.deinit();
        defer pair.server.deinit();
        var plaintext: [8165]u8 = @splat(0x42);
        var client_out: [frame.max_wire_record_len]u8 = undefined;

        const accepted = try pair.client.sendApplicationData(plaintext[0..8164], &client_out);
        pair.client.completeWrite();
        const event = try pair.server.receiveRecord(@constCast(accepted));
        try testing.expectEqual(@as(usize, 8164), event.application_data.len);
        try testing.expectEqual(@as(usize, 8164), pair.server.maxInboundPlaintext());

        var client_tx = try peer_layer.fromClientTx(&pair.client);
        defer client_tx.deinit();
        client_tx.inner_limit = frame.max_plaintext_len + 1;
        const oversized = try client_tx.encrypt(.application_data, &plaintext, &client_out);
        if (mode == .handshake) {
            try testing.expectError(
                error.RecordTooLarge,
                pair.server.receiveRecord(@constCast(oversized)),
            );
        } else {
            var session = pair.server.extractEstablished();
            defer session.deinit();
            try testing.expectEqual(@as(usize, 8164), session.maxInboundPlaintext());
            try testing.expectError(error.RecordTooLarge, session.receive(@constCast(oversized)));
        }
        try testing.expectEqual(.record_overflow, alert.alertForError(error.RecordTooLarge).?);
    }
}

// RFC 8449 §4 — without a client offer the server sends no response extension
// and retains the ordinary RFC 8446 §5.2 inbound maximum.
test "record_size_limit: unoffered negotiation leaves inbound maximum unchanged" {
    var pair = try connectedTestPairWithRecordLimit(null, 8165);
    defer pair.client.deinit();
    defer pair.server.deinit();
    var plaintext: [frame.max_plaintext_len]u8 = @splat(0x24);
    var client_out: [frame.max_wire_record_len]u8 = undefined;
    const record = try pair.client.sendApplicationData(&plaintext, &client_out);
    pair.client.completeWrite();
    const event = try pair.server.receiveRecord(@constCast(record));
    try testing.expectEqual(@as(usize, frame.max_plaintext_len), event.application_data.len);
    try testing.expectEqual(@as(usize, frame.max_plaintext_len), pair.server.maxInboundPlaintext());
}

// RFC 8449 §4 — a server does not reject a larger client offer, but its own
// TLS 1.3 writes remain capped at 2^14 application bytes.
test "record_size_limit: larger client offer clamps outbound records" {
    var pair = try connectedTestPairWithRecordLimit(16385, 8165);
    defer pair.client.deinit();
    defer pair.server.deinit();
    try testing.expectEqual(
        @as(usize, frame.max_plaintext_len),
        pair.server.maxOutboundPlaintext(),
    );
    var plaintext: [frame.max_plaintext_len + 1]u8 = @splat(0x42);
    var out: [frame.max_wire_record_len]u8 = undefined;
    try testing.expectError(
        error.PlaintextTooLarge,
        pair.server.sendApplicationData(&plaintext, &out),
    );
}

// RFC 8449 §4, RFC 8446 §4.6.3 — KeyUpdate changes traffic secrets without
// changing either direction's negotiated TLSInnerPlaintext limit.
test "record_size_limit: KeyUpdate preserves both direction limits" {
    var pair = try connectedTestPairWithRecordLimit(1024, 1024);
    defer pair.client.deinit();
    defer pair.server.deinit();
    var session = pair.server.extractEstablished();
    defer session.deinit();
    var out: [2048]u8 = undefined;
    var plaintext: [1024]u8 = @splat(0x42);

    _ = try session.sendKeyUpdate(&out, .update_not_requested);
    session.completeWrite();
    try testing.expectEqual(@as(usize, 1023), session.maxOutboundPlaintext());
    try testing.expectError(
        error.PlaintextTooLarge,
        session.sendApplicationData(&plaintext, &out),
    );

    const update = try pair.client.sendKeyUpdate(&out, .update_not_requested);
    pair.client.completeWrite();
    try testing.expectEqual(
        KeyUpdateRequest.update_not_requested,
        (try session.receive(@constCast(update))).key_update,
    );
    var client_tx = try peer_layer.fromClientTx(&pair.client);
    defer client_tx.deinit();
    client_tx.inner_limit = frame.max_plaintext_len + 1;
    const oversized = try client_tx.encrypt(.application_data, &plaintext, &out);
    try testing.expectError(error.RecordTooLarge, session.receive(@constCast(oversized)));
}

// RFC 8446 §5.5 — application data stops at the AEAD usage limit, but a
// KeyUpdate remains sendable at the limit and carries the connection across
// to a fresh epoch; RX accepts authentic peer records at the limit.
test "usage limit: KeyUpdate at the AEAD limit ratchets and application data continues" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();
    const limit = aead.keyUsageLimit(pair.server.cipherSuite());

    // Both sides are at the limit for the server's old TX epoch: the server's
    // next application record is refused, and the client's RX sequence matches
    // the peer's.
    pair.server.tx.seq = limit;
    pair.client.rx.seq = limit;
    var out: [frame.max_wire_record_len]u8 = undefined;
    try testing.expectError(
        error.KeyUpdateRequired,
        pair.server.sendApplicationData("over limit", &out),
    );
    try testing.expect(pair.server.txKeyUpdateDue());

    // KeyUpdate is encrypted under the old key at the limit, then TX ratchets.
    const update = try pair.server.sendKeyUpdate(&out, .update_not_requested);
    pair.server.completeWrite();
    var rx_buf: [frame.max_wire_record_len]u8 = undefined;
    @memcpy(rx_buf[0..update.len], update);
    const update_event = try pair.client.receiveRecord(rx_buf[0..update.len]);
    try testing.expectEqual(
        KeyUpdateRequest.update_not_requested,
        update_event.key_update,
    );
    try testing.expectEqual(@as(u64, 0), pair.server.tx.seq);
    try testing.expectEqual(@as(u64, 0), pair.client.rx.seq);

    // The next application record uses sequence 0 of the new epoch and the
    // client decrypts it after its RX ratchet.
    const application = try pair.server.sendApplicationData("after rekey", &out);
    pair.server.completeWrite();
    @memcpy(rx_buf[0..application.len], application);
    const app_event = try pair.client.receiveRecord(rx_buf[0..application.len]);
    try testing.expectEqualStrings("after rekey", app_event.application_data);
}

// RFC 8449 §4 — a large certificate flight fits the worst-case fragmentation
// buffer at both boundary limits, and short output leaves a clean retry epoch.
test "record_size_limit: large flight fragmentation and short-output retry" {
    try testing.expectEqual(@as(usize, 22126), ServerHandshake.max_fragmented_flight_out_len);
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var certificates: [12][]const u8 = undefined;
    @memset(&certificates, serverEcdsaCertDer());
    const credentials: Credentials = try .init(.init(&certificates), signer.signer());

    for ([_]u16{ 64, 512 }) |limit| {
        var client: ClientHandshake = .init(.{
            .leaf_key_storage = &test_client_leaf_key_storage,
            .keypairs = try .init(try .generate()),
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .record_size_limit = limit,
        });
        defer client.deinit();
        var client_out: [2048]u8 = undefined;
        const hello = try client.start(&client_out);
        client.completeWrite();
        var server: ServerHandshake = .init(
            .{ .credentials = .{ .single = credentials } },
            try testConfig(try .generate()),
        );
        defer server.deinit();
        var hello_out: [2048]u8 = undefined;
        _ = try server.acceptClientHello(hello, &hello_out);

        if (limit == 64) {
            // Far shorter than any flight: the core fails on the first
            // message it cannot fit, not on a signature-size assumption.
            var short: [64]u8 = undefined;
            const state_before = server.core.state();
            const sequence_before = server.tx.seq;
            try testing.expectError(
                error.BufferTooShort,
                server.sendServerFlight(&short),
            );
            try testing.expectEqual(state_before, server.core.state());
            try testing.expectEqual(sequence_before, server.tx.seq);
            try testing.expect(!server.hasPendingWrite());
        }

        var out: [ServerHandshake.max_fragmented_flight_out_len]u8 = undefined;
        const flight = (try server.sendServerFlight(&out)).?;
        try testing.expect(try expectProtectedRecordLimit(flight, limit) > 1);
        server.completeWrite();
    }
}

// RFC 8446 §4.1.3, §4.2.8, §4.2.11, Appendix D.4, RFC 10024 §4 — shared
// handshake storage reserves room for the largest ServerHello record plus the
// optional compatibility ChangeCipherSpec while the ClientHello is buffered.
test "max_server_hello_out_len covers the largest ServerHello record" {
    var share_data: buffer.Array(u8, hybrid_kex.max_server_share_len) = .empty;
    @memset(&share_data.buffer, 0x5a);
    share_data.resize(share_data.buffer.len);
    const key_share: server_hello.KeyShare = .{ .kem = .{
        .group = .secp384r1_mlkem1024,
        .data = share_data.constSlice(),
    } };
    const session_id: [32]u8 = @splat(0x3c);
    const random: [32]u8 = @splat(0x11);
    var msg_buf: [ServerHandshake.max_server_hello_out_len]u8 = undefined;
    const msg = try server_hello.encodeWithKeyShareAndPsk(
        &msg_buf,
        random,
        &session_id,
        .aes_256_gcm_sha384,
        &key_share,
        0xffff,
    );
    try testing.expectEqual(
        @as(usize, ServerHandshake.max_server_hello_out_len),
        frame.header_len + msg.len + compatibility_ccs_len,
    );
}

// RFC 8449 §4, RFC 8446 §4.6.3 — the client enforces both advertised limits,
// rejects oversized plaintext before encryption, and preserves them on ratchet.
test "record_size_limit: client enforces both directions across KeyUpdate" {
    var pair = try connectedTestPairWithRecordLimit(1024, 1024);
    defer pair.client.deinit();
    defer pair.server.deinit();
    var out: [frame.max_wire_record_len]u8 = undefined;
    const plaintext: [1024]u8 = @splat(0x42);

    try testing.expectEqual(@as(usize, 1023), pair.client.maxOutboundPlaintext());
    try testing.expectEqual(@as(usize, 1023), pair.client.maxInboundPlaintext());
    try testing.expectError(
        error.PlaintextTooLarge,
        pair.client.sendApplicationData(&plaintext, &out),
    );

    var server_tx = try peer_layer.fromServerTx(&pair.server);
    defer server_tx.deinit();
    server_tx.inner_limit = frame.max_plaintext_len + 1;
    const oversized = try server_tx.encrypt(.application_data, &plaintext, &out);
    try testing.expectError(
        error.RecordTooLarge,
        pair.client.receiveRecord(@constCast(oversized)),
    );
    try testing.expectEqual(.record_overflow, alert.alertForError(error.RecordTooLarge).?);

    const server_update = try pair.server.sendKeyUpdate(&out, .update_not_requested);
    pair.server.completeWrite();
    try testing.expectEqual(
        KeyUpdateRequest.update_not_requested,
        (try pair.client.receiveRecord(@constCast(server_update))).key_update,
    );
    const client_update = try pair.client.sendKeyUpdate(&out, .update_not_requested);
    pair.client.completeWrite();
    try testing.expectEqual(
        KeyUpdateRequest.update_not_requested,
        (try pair.server.receiveRecord(@constCast(client_update))).key_update,
    );
    try testing.expectEqual(@as(usize, 1023), pair.client.maxOutboundPlaintext());
    try testing.expectEqual(@as(usize, 1023), pair.client.maxInboundPlaintext());

    const accepted = try pair.client.sendApplicationData(plaintext[0..1023], &out);
    pair.client.completeWrite();
    const received = try pair.server.receiveRecord(@constCast(accepted));
    try testing.expectEqual(@as(usize, 1023), received.application_data.len);
}

// RFC 8449 §4 — a 512-byte offer fragments the authenticated server flight
// into concatenated protected records, which the client reassembles before
// application data flows in both directions.
test "record_size_limit: fragmented server flight completes and exchanges data" {
    var reassembly: [ClientHandshake.recommended_handshake_storage]u8 = undefined;
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
        .record_size_limit = 512,
        .reassembly = &reassembly,
    });
    defer client.deinit();
    var server: ServerHandshake = .init(
        .{ .record_size_limit = 512 },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;

    const hello = try client.start(&client_out);
    client.completeWrite();
    const sh = try server.acceptClientHello(hello, &server_out);
    try client.processServerHello(sh[frame.header_len..]);
    const flight = try sendTestFlight(&server, &server_out);
    try testing.expect(try expectProtectedRecordLimit(flight, 512) > 1);
    const client_finished = try clientAcceptServerFlight(&client, flight, &client_out, 512);
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expectEqual(@as(usize, 511), server.maxOutboundPlaintext());
    var oversized_plaintext: [512]u8 = @splat(0x42);
    try testing.expectError(
        error.PlaintextTooLarge,
        server.sendApplicationData(&oversized_plaintext, &server_out),
    );

    const outbound = try server.sendApplicationData("limited", &server_out);
    server.completeWrite();
    const inbound = try client.handleRecord(@constCast(outbound), &client_out);
    try testing.expectEqualStrings("limited", inbound.application_data);
    const reply = try client.sendApplicationData("reply", &client_out);
    client.completeWrite();
    const received = try server.receiveRecord(@constCast(reply));
    try testing.expectEqualStrings("reply", received.application_data);
}

// RFC 8446 §4.2.10, §4.6.1, §7.1 — the server derives the ticket PSK from the
// transcript through client Finished, emits one encrypted post-handshake record
// with its early-data limit, and the client derives the same storable PSK.
test "NewSessionTicket emission derives matching client and server PSKs" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    try testing.expectEqualSlices(u8, &.{0}, &prepared.ticket_nonce);

    const tx_before = pair.server.txKtlsInfo();
    var server_out: [512]u8 = undefined;
    const record = try pair.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "opaque-ticket",
            .max_early_data_size = 16384,
        },
        &server_out,
    );
    try testing.expect(pair.server.hasPendingWrite());
    const tx_after = pair.server.txKtlsInfo();
    try testing.expectEqual(
        mem.readInt(u64, &tx_before.rec_seq, .big) + 1,
        mem.readInt(u64, &tx_after.rec_seq, .big),
    );

    var client_out: [128]u8 = undefined;
    const event = try pair.client.handleRecord(server_out[0..record.len], &client_out);
    const nst = switch (event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    try testing.expectEqual(@as(u32, 3600), nst.ticket_lifetime);
    try testing.expectEqual(@as(u32, 0x12345678), nst.ticket_age_add);
    try testing.expectEqualSlices(u8, &prepared.ticket_nonce, nst.ticket_nonce);
    try testing.expectEqualStrings("opaque-ticket", nst.ticket);
    try testing.expectEqual(@as(?u32, 16384), nst.max_early_data_size);

    var session = try pair.client.deriveSessionTicket(nst);
    defer session.secureZero();
    try testing.expectEqual(prepared.cipher_suite, session.cipher_suite);
    try testing.expectEqualSlices(u8, prepared.psk.constSlice(), session.psk.constSlice());
    pair.server.completeWrite();
}

// RFC 8446 §4.6.1 — a prepared PSK belongs to exactly one pending nonce. A
// stale object cannot emit or discard the current ticket obligation.
test "NewSessionTicket emission rejects stale prepared PSK objects" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    var stale = prepared;
    defer stale.secureZero();
    stale.ticket_nonce[0] += 1;

    var out: [256]u8 = @splat(0xaa);
    try testing.expectError(
        error.InvalidTicketPsk,
        pair.server.sendNewSessionTicket(
            &stale,
            .{
                .ticket_lifetime = 3600,
                .ticket_age_add = 0x12345678,
                .ticket = "opaque-ticket",
            },
            &out,
        ),
    );
    try testing.expect(mem.allEqual(u8, &out, 0xaa));
    try testing.expect(pair.server.hasPendingTicket());
    try testing.expectError(error.InvalidTicketPsk, pair.server.discardTicketPsk(&stale));
    try pair.server.discardTicketPsk(&prepared);
}

// RFC 8446 §4.2.11, §4.6.1, §7.1 — a tls-issued ticket resumes against a
// tls server, and the resumed connection can derive and emit a fresh ticket.
test "server-issued NewSessionTicket resumes and can be renewed" {
    var initial = try connectedTestPair();
    defer initial.client.deinit();
    defer initial.server.deinit();

    var first_psk = try initial.server.deriveTicketPsk();
    defer first_psk.secureZero();
    var initial_server_out: [256]u8 = undefined;
    const first_record = try initial.server.sendNewSessionTicket(
        &first_psk,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "issued-by-tls",
        },
        &initial_server_out,
    );
    var initial_client_out: [64]u8 = undefined;
    const first_event = try initial.client.handleRecord(
        initial_server_out[0..first_record.len],
        &initial_client_out,
    );
    const first_nst = switch (first_event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    var session = try initial.client.deriveSessionTicket(first_nst);
    defer session.secureZero();
    initial.server.completeWrite();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &session,
        .age_ms = 0,
    } });
    client.completeWrite();

    const Lookup = struct {
        const Context = struct {
            identity: []const u8,
            psk: []const u8,
            cipher_suite: CipherSuite,
        };
        fn lookup(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, query.identity, ctx.identity)) return false;
            out.* = .init(ctx.psk, ctx.cipher_suite);
            return true;
        }
    };
    var lookup_context: Lookup.Context = .{
        .identity = session.identity.constSlice(),
        .psk = session.psk.constSlice(),
        .cipher_suite = session.cipher_suite,
    };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supported_suites = &.{session.cipher_suite};

    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.core.selectedPsk() != null);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const handshake_event = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (handshake_event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expect(server.isResumed());

    var renewed_psk = try server.deriveTicketPsk();
    defer renewed_psk.secureZero();
    try testing.expect(!mem.eql(
        u8,
        first_psk.psk.constSlice(),
        renewed_psk.psk.constSlice(),
    ));
    const renewed_record = try server.sendNewSessionTicket(
        &renewed_psk,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x87654321,
            .ticket = "renewed-by-tls",
        },
        &server_out,
    );
    const renewed_event = try client.handleRecord(
        server_out[0..renewed_record.len],
        &client_out,
    );
    const renewed_nst = switch (renewed_event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    var renewed_session = try client.deriveSessionTicket(renewed_nst);
    defer renewed_session.secureZero();
    try testing.expectEqualSlices(
        u8,
        renewed_psk.psk.constSlice(),
        renewed_session.psk.constSlice(),
    );
}

// RFC 8446 §4.6.1, §4.2.11 — a client resumes directly from compact ticket
// bytes: encode a server-issued SessionTicket, borrow it with `decodeView`,
// and complete the resumption handshake without inflating the struct.
test "compact SessionTicket bytes resume a server-issued ticket" {
    var initial = try connectedTestPair();
    defer initial.client.deinit();
    defer initial.server.deinit();

    var prepared = try initial.server.deriveTicketPsk();
    defer prepared.secureZero();
    var initial_server_out: [256]u8 = undefined;
    const ticket_record = try initial.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "compact-ticket",
        },
        &initial_server_out,
    );
    var initial_client_out: [64]u8 = undefined;
    const ticket_event = try initial.client.handleRecord(
        initial_server_out[0..ticket_record.len],
        &initial_client_out,
    );
    const nst = switch (ticket_event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    var session = try initial.client.deriveSessionTicket(nst);
    defer session.secureZero();
    initial.server.completeWrite();

    var encoded_buf: [ClientHandshake.SessionTicket.max_encoded_len]u8 = undefined;
    const encoded = try session.encode(&encoded_buf);
    try testing.expect(encoded.len <= 200);
    const view = try ClientHandshake.SessionTicket.decodeView(encoded);

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption_view = .{
        .ticket = view,
        .age_ms = 0,
    } });
    client.completeWrite();

    const Lookup = struct {
        const Context = struct {
            identity: []const u8,
            psk: []const u8,
            cipher_suite: CipherSuite,
        };
        fn lookup(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, query.identity, ctx.identity)) return false;
            out.* = .init(ctx.psk, ctx.cipher_suite);
            return true;
        }
    };
    var lookup_context: Lookup.Context = .{
        .identity = view.identity,
        .psk = view.psk,
        .cipher_suite = view.cipher_suite,
    };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supported_suites = &.{view.cipher_suite};

    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.core.selectedPsk() != null);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const handshake_event = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (handshake_event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expect(server.isResumed());
    try testing.expect(client.isResumed());
}

// RFC 8446 §4.6.1 — ticket nonces and derived PSKs are unique per connection,
// and server emission is bounded to the 32-ticket receive limit tls enforces.
test "NewSessionTicket emission owns unique bounded nonces" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var previous_psk: [48]u8 = undefined;
    var previous_psk_len: usize = 0;
    var server_out: [256]u8 = undefined;
    var client_out: [64]u8 = undefined;
    for (0..max_new_session_tickets) |i| {
        var prepared = try pair.server.deriveTicketPsk();
        defer prepared.secureZero();
        try testing.expectEqual(@as(u8, @intCast(i)), prepared.ticket_nonce[0]);
        if (i != 0) {
            try testing.expect(!mem.eql(
                u8,
                previous_psk[0..previous_psk_len],
                prepared.psk.constSlice(),
            ));
        }
        previous_psk_len = prepared.psk.len;
        @memcpy(previous_psk[0..previous_psk_len], prepared.psk.constSlice());

        const identity = [_]u8{@intCast(i)};
        const record = try pair.server.sendNewSessionTicket(
            &prepared,
            .{
                .ticket_lifetime = 60,
                .ticket_age_add = @intCast(i),
                .ticket = &identity,
            },
            &server_out,
        );
        pair.server.completeWrite();
        const event = try pair.client.handleRecord(server_out[0..record.len], &client_out);
        const nst = switch (event) {
            .new_session_ticket => |ticket| ticket,
            else => return error.UnexpectedEvent,
        };
        try testing.expectEqual(@as(u32, @intCast(i)), nst.ticket_age_add);
    }
    try testing.expectError(
        error.TooManyNewSessionTickets,
        pair.server.deriveTicketPsk(),
    );
}

// RFC 8446 §4.6.1, §4.6.3 — a prepared ticket obeys the common write latch,
// waits behind an owed KeyUpdate response, and cannot cross the kTLS TX boundary.
test "NewSessionTicket emission enforces write and kTLS ordering" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    const params: TicketParams = .{
        .ticket_lifetime = 60,
        .ticket_age_add = 1,
        .ticket = "ticket",
    };
    var out: [128]u8 = undefined;

    pair.server.pending_write.mark();
    try testing.expectError(
        error.PendingWrite,
        pair.server.sendNewSessionTicket(&prepared, params, &out),
    );
    pair.server.completeWrite();

    pair.server.key_update_obligation = .response_owed;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        pair.server.sendNewSessionTicket(&prepared, params, &out),
    );
    pair.server.key_update_obligation = .none;

    try testing.expectError(error.PendingTicket, pair.server.markKtlsTxInstalled());
    try pair.server.discardTicketPsk(&prepared);
    try pair.server.markKtlsTxInstalled();
    try testing.expectError(error.KtlsTxActive, pair.server.deriveTicketPsk());
    try testing.expectError(
        error.KtlsTxActive,
        pair.server.sendNewSessionTicket(&prepared, params, &out),
    );
}

// RFC 8446 §4.6.1 — encoding failures neither consume the prepared ticket nor
// advance the application write sequence, so the caller may correct and retry.
test "NewSessionTicket emission preserves state on encoding failure" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    const tx_before = pair.server.txKtlsInfo();

    var short_out: [RecordLayer.overhead]u8 = @splat(0xa5);
    const short_before = short_out;
    try testing.expectError(
        error.BufferTooShort,
        pair.server.sendNewSessionTicket(
            &prepared,
            .{
                .ticket_lifetime = 60,
                .ticket_age_add = 1,
                .ticket = "retry",
            },
            &short_out,
        ),
    );
    try testing.expectEqualSlices(u8, &short_before, &short_out);
    try testing.expect(pair.server.hasPendingTicket());
    try testing.expect(!pair.server.hasPendingWrite());
    try testing.expectEqual(tx_before, pair.server.txKtlsInfo());

    var too_large: [max_ticket_identity_len + 1]u8 = @splat(0);
    var out: [max_out_len]u8 = undefined;
    try testing.expectError(
        error.TicketTooLong,
        pair.server.sendNewSessionTicket(
            &prepared,
            .{
                .ticket_lifetime = 60,
                .ticket_age_add = 1,
                .ticket = &too_large,
            },
            &out,
        ),
    );
    try testing.expect(pair.server.hasPendingTicket());
    try testing.expect(!pair.server.hasPendingWrite());
    try testing.expectEqual(tx_before, pair.server.txKtlsInfo());

    const record = try pair.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 60,
            .ticket_age_add = 2,
            .ticket = "retry",
        },
        &out,
    );
    try testing.expect(record.len > RecordLayer.overhead);
}

// RFC 8446 §4.6.1 — abandoning a prepared ticket burns its nonce and erases
// its PSK so a later ticket cannot accidentally reuse that key material.
test "discardTicketPsk burns nonce and erases key material" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var discarded = try pair.server.deriveTicketPsk();
    try pair.server.discardTicketPsk(&discarded);
    try testing.expect(mem.allEqual(u8, mem.asBytes(&discarded), 0));

    var next = try pair.server.deriveTicketPsk();
    defer next.secureZero();
    try testing.expectEqual(@as(u8, 1), next.ticket_nonce[0]);
}

// RFC 8446 §4.4.2, §4.4.4 — when the server requests client authentication
// and the client has no credentials, optional client auth accepts an empty
// Certificate followed by Finished.
test "processClientFinished: optional client auth accepts empty Certificate" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [2048]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .optional,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };

    var inspect_rx = try peer_layer.fromServerRx(&server);
    defer inspect_rx.deinit();
    var inspect_buf: [1024]u8 = undefined;
    @memcpy(inspect_buf[0..client_finished_record.len], client_finished_record);
    const dec = try inspect_rx.decrypt(inspect_buf[0..client_finished_record.len]);
    var hr: HandshakeReader = .init(dec.content);
    const cert = (try hr.next()).?;
    try testing.expectEqual(.certificate, cert.type);
    try testing.expectEqual(.empty, try certificate.parseClientCertificate(cert.raw, &.{}));
    try testing.expectEqual(.finished, (try hr.next()).?.type);
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());

    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expectEqual(.connected, server.state());
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
    try testing.expectEqual(@as(?Certificate.Parsed, null), server.clientCertificate());
    try testing.expectEqual(@as(?[]const u8, null), server.peerLeafDer());
}

// RFC 8446 §4.4.2 — a server that requires client authentication rejects an
// empty client Certificate with certificate_required.
test "processClientFinished: required client auth rejects empty Certificate" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [2048]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var handshake_tx = try peer_layer.fromServerTx(&server);
    defer handshake_tx.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    try testing.expectError(
        error.ClientCertificateRequired,
        server.processClientFinished(client_out[0..client_finished_record.len]),
    );
    try testing.expectEqual(.wait_client_finished, server.state());

    // RFC 8446 §4.4.4 — records after the server Finished, including alerts
    // rejecting client authentication, use application traffic keys even
    // though the client flight was received with the handshake read key.
    const alert_record = try server.sendAlert(.certificate_required, &server_out);
    var handshake_copy: [64]u8 = undefined;
    @memcpy(handshake_copy[0..alert_record.len], alert_record);
    try testing.expectError(
        error.AuthenticationFailed,
        handshake_tx.decrypt(handshake_copy[0..alert_record.len]),
    );
    try testing.expectError(
        error.PeerAlert,
        client.handleRecord(server_out[0..alert_record.len], &client_out),
    );
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .certificate_required }),
        client.lastPeerAlert(),
    );
}

// draft-ietf-tls-mldsa-06 §3.2 — required client auth with an ML-DSA-65
// client credential: the client signs CertificateVerify through the provider
// seam, the server verifies it against the 1,952-byte leaf key, and the
// server retains a 5,563-byte leaf DER in caller-provided storage.
test "processClientFinished: required client auth verifies ML-DSA-65 client CV" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    // ziglint-ignore: Z007 -- Fixture imports stay test-local for published packages (#66).
    const fixtures = @import("fixtures");
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 1_800_000_000,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_signer: signature.PrivateKey = try .fromPem(
        .mldsa65,
        fixtures.mldsa65_leaf_key_pem,
    );
    defer client_signer.deinit();
    try client_signer.pairsWith(&fixtures.mldsa65_client_der);
    client.core.credentials = try .init(
        .init(&.{&fixtures.mldsa65_client_der}),
        client_signer.signer(),
    );
    var client_out: [32768]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var client_cert_storage: [8192]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [32768]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [32768]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expectEqual(.connected, server.state());
    try testing.expectEqualSlices(
        u8,
        &fixtures.mldsa65_client_der,
        server.clientCertificateDer().?,
    );
}

// RFC 8446 §4.4.2, §4.4.3, §4.4.4 — required client auth with real client
// credentials: the client sends Certificate (chain) + CertificateVerify, the
// server verifies the CertificateVerify against the client leaf public key and
// accepts the handshake. insecure_no_client_chain_anchor is set so the
// self-signed fixture chain is accepted without a trust bundle; the
// CertificateVerify still proves possession of the private key. This exercises
// the client sign path through the real handleRecord drive loop.
test "processClientFinished: required client auth verifies real client Certificate + CV" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    // Client credentials: the client fixture has clientAuth EKU so the
    // server's leaf EKU/KU enforcement (leaf_usage=.client_auth) accepts it.
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.core.credentials = try .init(.init(&.{clientEcdsaCertDer()}), client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
    try testing.expectEqual(@as(?Certificate.Parsed, null), server.clientCertificate());
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    // The server flight includes a CertificateRequest; the client now has
    // credentials, so its Finished carries Certificate + CertificateVerify.
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };

    // Inspect the client flight: Certificate (non-empty) + CertificateVerify +
    // Finished, in that order. RFC 8446 §4.4.2, §4.4.3, §4.4.4.
    var inspect_rx = try peer_layer.fromServerRx(&server);
    defer inspect_rx.deinit();
    var inspect_buf: [4096]u8 = undefined;
    @memcpy(inspect_buf[0..client_finished_record.len], client_finished_record);
    const dec = try inspect_rx.decrypt(inspect_buf[0..client_finished_record.len]);
    var hr: HandshakeReader = .init(dec.content);
    const cert_msg = (try hr.next()).?;
    try testing.expectEqual(.certificate, cert_msg.type);
    try testing.expectEqual(.present, try certificate.parseClientCertificate(cert_msg.raw, &.{}));
    const cv_msg = (try hr.next()).?;
    try testing.expectEqual(.certificate_verify, cv_msg.type);
    try testing.expectEqual(.finished, (try hr.next()).?.type);
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());

    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expectEqual(.connected, server.state());

    const retained_der = server.clientCertificateDer().?;
    try testing.expectEqualSlices(u8, clientEcdsaCertDer(), retained_der);
    try testing.expectEqualSlices(u8, clientEcdsaCertDer(), server.peerLeafDer().?);
    const retained = server.clientCertificate().?;
    const presented: Certificate = .{ .buffer = clientEcdsaCertDer(), .index = 0 };
    const parsed_presented = try presented.parse();
    try testing.expectEqualSlices(u8, parsed_presented.subject(), retained.subject());
    const expected_san = parsed_presented.subject_alt_name_slice;
    const actual_san = retained.subject_alt_name_slice;
    try testing.expectEqualSlices(
        u8,
        parsed_presented.certificate.buffer[expected_san.start..expected_san.end],
        retained.certificate.buffer[actual_san.start..actual_san.end],
    );

    // RFC 8446 §7.1 — the ticket PSK binds the complete client-auth flight,
    // including Certificate, CertificateVerify, and client Finished.
    var ticket_psk = try server.deriveTicketPsk();
    defer ticket_psk.secureZero();
    const ticket_record = try server.sendNewSessionTicket(
        &ticket_psk,
        .{
            .ticket_lifetime = 60,
            .ticket_age_add = 0x12345678,
            .ticket = "client-auth-ticket",
        },
        &server_out,
    );
    var nst_out: [64]u8 = undefined;
    const ticket_event = try client.handleRecord(
        server_out[0..ticket_record.len],
        &nst_out,
    );
    const nst = switch (ticket_event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    var session = try client.deriveSessionTicket(nst);
    defer session.secureZero();
    try testing.expectEqualSlices(
        u8,
        ticket_psk.psk.constSlice(),
        session.psk.constSlice(),
    );
    server.completeWrite();
}

// RFC 8446 §4.4.3, §4.4.4 — a chain-valid client identity is not retained
// unless CertificateVerify and Finished both authenticate the client.
test "processClientFinished: bad client Finished does not retain identity" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.core.credentials = try .init(.init(&.{clientEcdsaCertDer()}), client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };

    var inspect_rx = try peer_layer.fromServerRx(&server);
    defer inspect_rx.deinit();
    var inspect_buf: [4096]u8 = undefined;
    @memcpy(inspect_buf[0..client_finished_record.len], client_finished_record);
    const dec = try inspect_rx.decrypt(inspect_buf[0..client_finished_record.len]);
    dec.content[dec.content.len - 1] ^= 0xff;

    var tampered_tx = try peer_layer.fromServerRx(&server);
    defer tampered_tx.deinit();
    var tampered_wire: [4096]u8 = undefined;
    const tampered_record = try tampered_tx.encrypt(.handshake, dec.content, &tampered_wire);
    client.completeWrite();
    try testing.expectError(
        error.InvalidVerifyData,
        server.processClientFinished(tampered_wire[0..tampered_record.len]),
    );
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expectEqual(@as(usize, 0), server.core.client_auth.certificate_storage.len);
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
}

// RFC 8446 §4.4.2, §4.4.3 — omitting caller-owned retention storage does not
// prevent successful client authentication; the verified identity is null.
test "processClientFinished: client identity requires caller-owned storage" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.core.credentials = try .init(.init(&.{clientEcdsaCertDer()}), client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);

    try testing.expectEqual(.connected, server.state());
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
    try testing.expectEqual(@as(?Certificate.Parsed, null), server.clientCertificate());
}

// RFC 8446 §4.4.3 — a client CertificateVerify whose signature does not match
// the leaf certificate public key is rejected (decrypt_error). The client
// presents the fixture cert but signs with a different private key.
test "processClientFinished: required client auth rejects forged CertificateVerify" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    // Present the client fixture cert (clientAuth EKU) but sign with a DISTINCT
    // private key (all-zeros scalar is invalid for P-256; use a deterministic
    // non-fixture scalar).
    const wrong_scalar = @as([32]u8, @splat(0x42));
    var client_signer: signature.PrivateKey = try .fromP256Scalar(&wrong_scalar);
    defer client_signer.deinit();
    client.core.credentials = try .init(.init(&.{clientEcdsaCertDer()}), client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    // The server verifies the CertificateVerify against the fixture cert's
    // public key, but the signature was made with a different key.
    try testing.expectError(
        error.SignatureVerificationFailed,
        server.processClientFinished(client_out[0..client_finished_record.len]),
    );
}

fn expectServerLeafStorageRejected(policy: ClientAuthPolicy, storage: ?[]u8) !void {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.core.credentials = try .init(.init(&.{clientEcdsaCertDer()}), client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{
            .client_auth = policy,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    var record_copy: [4096]u8 = undefined;
    @memcpy(record_copy[0..client_finished_record.len], client_finished_record);
    const core_state = server.core.state();
    try testing.expectEqual(State.wait_client_finished, server.state());
    for (0..2) |_| {
        var attempt: [4096]u8 = undefined;
        @memcpy(
            attempt[0..client_finished_record.len],
            record_copy[0..client_finished_record.len],
        );
        try testing.expectError(
            error.CertificateKeyTooLarge,
            server.processClientFinished(attempt[0..client_finished_record.len]),
        );
        try testing.expectEqual(State.wait_client_finished, server.state());
        try testing.expectEqual(core_state, server.core.state());
        try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
    }
}

// RFC 8446 §4.4.2 — a server retaining a client leaf public key between
// Certificate and CertificateVerify requires caller-owned storage; missing
// or undersized storage rejects the Certificate cleanly for optional and
// required client authentication.
test "processClientFinished: missing leaf key storage rejects client Certificate cleanly" {
    var tiny = [_]u8{0xaa};
    for ([_]ClientAuthPolicy{ .optional, .required }) |policy| {
        try expectServerLeafStorageRejected(policy, null);
        try expectServerLeafStorageRejected(policy, tiny[0..]);
    }
}

// RFC 8446 §4.2.3, §4.4.2.2 — reproduce #209: a server must not send a
// certificate whose signature algorithm is excluded by signature_algorithms_cert.
test "sendServerFlight: excluded signature_algorithms_cert gets handshake_failure" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    try setScenarioCredentials(&server, &.{serverEcdsaCertDer()}, signer.signer());
    var sh_out: [256]u8 = undefined;
    _ = try acceptWithSignatureOffersForTest(
        &server,
        &.{.ecdsa_secp256r1_sha256},
        &.{.rsa_pkcs1_sha256},
        &sh_out,
    );

    var flight_rx = try peer_layer.fromServerTx(&server);
    defer flight_rx.deinit();
    var flight_out: [4096]u8 = undefined;
    const failure: FlightError = if (server.sendServerFlight(&flight_out)) |record| {
        // On unpatched code, the server ignores signature_algorithms_cert and
        // sends the ECDSA-signed certificate the client declared it cannot verify.
        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(record.?, &flight_rx, &leaf_buf);
        const parsed = try (Certificate{ .buffer = leaf_der, .index = 0 }).parse();
        try testing.expectEqual(
            Certificate.Algorithm.ecdsa_with_SHA256,
            parsed.signature_algorithm,
        );
        return error.UnverifiableCertificateEmitted;
    } else |err| err;
    try testing.expectEqual(error.NoCommonSignatureScheme, failure);
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(failure).?,
    );

    var alert_rx = try peer_layer.fromServerTx(&server);
    defer alert_rx.deinit();
    var alert_out: [64]u8 = undefined;
    const alert_record = try server.sendAlert(.handshake_failure, &alert_out);
    var alert_wire: [64]u8 = undefined;
    @memcpy(alert_wire[0..alert_record.len], alert_record);
    const dec = try alert_rx.decrypt(alert_wire[0..alert_record.len]);
    const received = try alert.parse(dec.content);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.handshake_failure, received.description);
}

// RFC 8446 §4.2.3, §4.4.2.2 — when signature_algorithms_cert is omitted, the
// server falls back to signature_algorithms for certificate chain selection.
test "sendServerFlight: omitted signature_algorithms_cert falls back" {
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;
    var signer: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer signer.deinit();

    // rsa_pss_cert_der is signed with sha256WithRSAEncryption (rsa_pkcs1_sha256).
    // Omitting signature_algorithms_cert with only rsa_pss_rsae_sha256 in
    // signature_algorithms satisfies CertificateVerify but excludes the cert.
    var rejected: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer rejected.deinit();
    try setScenarioCredentials(&rejected, &.{serverRsaPssCertDer()}, signer.signer());
    var sh_out: [256]u8 = undefined;
    _ = try acceptWithSignatureOffersForTest(
        &rejected,
        &.{.rsa_pss_rsae_sha256},
        null,
        &sh_out,
    );

    var flight_rx = try peer_layer.fromServerTx(&rejected);
    defer flight_rx.deinit();
    var flight_out: [4096]u8 = undefined;
    const failure: FlightError = if (rejected.sendServerFlight(&flight_out)) |rec| {
        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(rec.?, &flight_rx, &leaf_buf);
        const parsed = try (Certificate{ .buffer = leaf_der, .index = 0 }).parse();
        try testing.expectEqual(
            Certificate.Algorithm.sha256WithRSAEncryption,
            parsed.signature_algorithm,
        );
        return error.UnverifiableCertificateEmitted;
    } else |err| err;
    try testing.expectEqual(error.NoCommonSignatureScheme, failure);
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(failure).?,
    );

    var alert_rx = try peer_layer.fromServerTx(&rejected);
    defer alert_rx.deinit();
    var alert_out: [64]u8 = undefined;
    const alert_record = try rejected.sendAlert(.handshake_failure, &alert_out);
    var alert_wire: [64]u8 = undefined;
    @memcpy(alert_wire[0..alert_record.len], alert_record);
    const dec = try alert_rx.decrypt(alert_wire[0..alert_record.len]);
    const received = try alert.parse(dec.content);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.handshake_failure, received.description);

    // Adding rsa_pkcs1_sha256 to signature_algorithms with signature_algorithms_cert
    // still omitted allows the fallback path to complete the handshake normally.
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloWithSignatureOffersForTest(
        &ch_buf,
        client_keypair,
        &.{ .rsa_pss_rsae_sha256, .rsa_pkcs1_sha256 },
        null,
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var accepted: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer accepted.deinit();
    try setScenarioCredentials(&accepted, &.{serverRsaPssCertDer()}, signer.signer());
    const sh_record = try accepted.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );
    const flight_record = (try accepted.sendServerFlight(&flight_out)).?;

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    injectClientHelloForTest(&client, ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    var flight_copy: [4096]u8 = undefined;
    @memcpy(flight_copy[0..flight_record.len], flight_record);
    var fin_out: [256]u8 = undefined;
    const ev = try client.handleRecord(flight_copy[0..flight_record.len], &fin_out);
    try testing.expectEqual(.connected, client.state());
    accepted.completeWrite();
    var fin_copy: [256]u8 = undefined;
    @memcpy(fin_copy[0..ev.write.len], ev.write);
    var srv_out: [64]u8 = undefined;
    _ = try accepted.handleRecord(fin_copy[0..ev.write.len], &srv_out);
    try testing.expectEqual(.connected, accepted.state());
}

// RFC 8446 §4.2.3, §4.4.2.2 — a client permitting the chain's algorithm in
// signature_algorithms_cert completes the full handshake normally.
test "sendServerFlight: permitted signature_algorithms_cert completes handshake" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloWithSignatureOffersForTest(
        &ch_buf,
        client_keypair,
        &.{.ecdsa_secp256r1_sha256},
        &.{.ecdsa_secp256r1_sha256},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    try setScenarioCredentials(&server, &.{serverEcdsaCertDer()}, signer.signer());
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );
    var flight_out: [4096]u8 = undefined;
    const flight_record = (try server.sendServerFlight(&flight_out)).?;

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    injectClientHelloForTest(&client, ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    var flight_copy: [4096]u8 = undefined;
    @memcpy(flight_copy[0..flight_record.len], flight_record);
    var fin_out: [256]u8 = undefined;
    const ev = try client.handleRecord(flight_copy[0..flight_record.len], &fin_out);
    try testing.expectEqual(.connected, client.state());
    server.completeWrite();
    var fin_copy: [256]u8 = undefined;
    @memcpy(fin_copy[0..ev.write.len], ev.write);
    var srv_out: [64]u8 = undefined;
    _ = try server.handleRecord(fin_copy[0..ev.write.len], &srv_out);
    try testing.expectEqual(.connected, server.state());
}

// RFC 8446 §4.2.3, §4.4.2.2 — a server with two chains picks the one the
// client can verify via signature_algorithms_cert, rather than its own
// preference order, even when signature_algorithms allows both signers.
test "sendServerFlight: two-chain server selects the chain the client can verify" {
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;
    var rsa_key: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer rsa_key.deinit();
    var ecdsa_key: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer ecdsa_key.deinit();

    const rsa_cred: Credentials = try .init(
        .{ .single = serverRsaPssCertDer() },
        rsa_key.signer(),
    );
    const ecdsa_cred: Credentials = try .init(
        .{ .single = serverEcdsaCertDer() },
        ecdsa_key.signer(),
    );
    const both_cv = [_]SignatureScheme{ .rsa_pss_rsae_sha256, .ecdsa_secp256r1_sha256 };

    // Case 1: server prefers RSA first, but client's signature_algorithms_cert
    // allows only ECDSA -> server must select the second (ECDSA) chain.
    {
        const candidates = [_]Credentials{ rsa_cred, ecdsa_cred };
        const client_keypair: x25519.KeyPair = try .generate();
        var ch_buf: [512]u8 = undefined;
        const ch = try encodeClientHelloWithSignatureOffersForTest(
            &ch_buf,
            client_keypair,
            &both_cv,
            &.{.ecdsa_secp256r1_sha256},
        );
        var ch_record: [1024]u8 = undefined;
        const header: frame.Header = .init(.handshake, @intCast(ch.len));
        header.write(ch_record[0..frame.header_len]);
        @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

        var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
        defer server.deinit();
        try setScenarioCandidates(&server, &candidates);
        var sh_out: [256]u8 = undefined;
        const sh_record = try server.acceptClientHello(
            ch_record[0 .. frame.header_len + ch.len],
            &sh_out,
        );
        var flight_rx = try peer_layer.fromServerTx(&server);
        defer flight_rx.deinit();
        var flight_out: [4096]u8 = undefined;
        const flight_record = (try server.sendServerFlight(&flight_out)).?;

        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(flight_record, &flight_rx, &leaf_buf);
        try testing.expectEqualSlices(u8, serverEcdsaCertDer(), leaf_der);

        var client: ClientHandshake = .init(.{
            .leaf_key_storage = &test_client_leaf_key_storage,
            .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
            .host_name = "ztls.server.test",
            .now_sec = 0,
            .random = .zero,
            .insecure_no_chain_anchor = true,
        });
        defer client.deinit();
        injectClientHelloForTest(&client, ch);
        try client.processServerHello(sh_record[frame.header_len..]);
        var flight_copy: [4096]u8 = undefined;
        @memcpy(flight_copy[0..flight_record.len], flight_record);
        var fin_out: [256]u8 = undefined;
        _ = try client.handleRecord(flight_copy[0..flight_record.len], &fin_out);
        try testing.expectEqual(.connected, client.state());
    }

    // Case 2: server prefers ECDSA first, but client's signature_algorithms_cert
    // allows only rsa_pkcs1_sha256 -> server must select the second (RSA) chain.
    {
        const candidates = [_]Credentials{ ecdsa_cred, rsa_cred };
        const client_keypair: x25519.KeyPair = try .generate();
        var ch_buf: [512]u8 = undefined;
        const ch = try encodeClientHelloWithSignatureOffersForTest(
            &ch_buf,
            client_keypair,
            &both_cv,
            &.{.rsa_pkcs1_sha256},
        );
        var ch_record: [1024]u8 = undefined;
        const header: frame.Header = .init(.handshake, @intCast(ch.len));
        header.write(ch_record[0..frame.header_len]);
        @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

        var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
        defer server.deinit();
        try setScenarioCandidates(&server, &candidates);
        var sh_out: [256]u8 = undefined;
        const sh_record = try server.acceptClientHello(
            ch_record[0 .. frame.header_len + ch.len],
            &sh_out,
        );
        var flight_rx = try peer_layer.fromServerTx(&server);
        defer flight_rx.deinit();
        var flight_out: [4096]u8 = undefined;
        const flight_record = (try server.sendServerFlight(&flight_out)).?;

        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(flight_record, &flight_rx, &leaf_buf);
        try testing.expectEqualSlices(u8, serverRsaPssCertDer(), leaf_der);

        var client: ClientHandshake = .init(.{
            .leaf_key_storage = &test_client_leaf_key_storage,
            .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .insecure_no_chain_anchor = true,
        });
        defer client.deinit();
        injectClientHelloForTest(&client, ch);
        try client.processServerHello(sh_record[frame.header_len..]);
        var flight_copy: [4096]u8 = undefined;
        @memcpy(flight_copy[0..flight_record.len], flight_record);
        var fin_out: [256]u8 = undefined;
        _ = try client.handleRecord(flight_copy[0..flight_record.len], &fin_out);
        try testing.expectEqual(.connected, client.state());
    }

    // Case 3: neither chain matches signature_algorithms_cert -> handshake_failure.
    {
        const candidates = [_]Credentials{ rsa_cred, ecdsa_cred };
        var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
        defer server.deinit();
        try setScenarioCandidates(&server, &candidates);
        var sh_out: [256]u8 = undefined;
        _ = try acceptWithSignatureOffersForTest(&server, &both_cv, &.{.ed25519}, &sh_out);
        var flight_out: [4096]u8 = undefined;
        try testing.expectError(
            error.NoCommonSignatureScheme,
            server.sendServerFlight(&flight_out),
        );
    }
}

// RFC 8446 §4.2.3, §4.4.2.2 — a server certificate signed with RSASSA-PSS
// (SHA-256) matches a client offering rsa_pss_rsae_sha256 in
// signature_algorithms_cert or fallback signature_algorithms, and is rejected
// when excluded.
test "sendServerFlight: RSASSA-PSS signed certificate matches rsa_pss_rsae_sha256" {
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;
    var signer: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer signer.deinit();

    // Explicit signature_algorithms_cert=[rsa_pss_rsae_sha256] accepts the
    // RSASSA-PSS-signed certificate and emits it in the server flight.
    {
        var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
        defer server.deinit();
        try setScenarioCredentials(&server, &.{serverRsaPssSignedCertDer()}, signer.signer());
        var sh_out: [256]u8 = undefined;
        _ = try acceptWithSignatureOffersForTest(
            &server,
            &.{.rsa_pss_rsae_sha256},
            &.{.rsa_pss_rsae_sha256},
            &sh_out,
        );
        var flight_rx = try peer_layer.fromServerTx(&server);
        defer flight_rx.deinit();
        var flight_out: [4096]u8 = undefined;
        const flight_record = (try server.sendServerFlight(&flight_out)).?;
        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(flight_record, &flight_rx, &leaf_buf);
        try testing.expectEqualSlices(u8, serverRsaPssSignedCertDer(), leaf_der);
    }

    // Omitted signature_algorithms_cert falls back to signature_algorithms,
    // which includes rsa_pss_rsae_sha256 -> succeeds.
    {
        var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
        defer server.deinit();
        try setScenarioCredentials(&server, &.{serverRsaPssSignedCertDer()}, signer.signer());
        var sh_out: [256]u8 = undefined;
        _ = try acceptWithSignatureOffersForTest(
            &server,
            &.{.rsa_pss_rsae_sha256},
            null,
            &sh_out,
        );
        var flight_out: [4096]u8 = undefined;
        try testing.expect((try server.sendServerFlight(&flight_out)) != null);
    }

    // Excluding rsa_pss_rsae_sha256 from signature_algorithms_cert rejects the
    // RSASSA-PSS-signed certificate with NoCommonSignatureScheme.
    {
        var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
        defer server.deinit();
        try setScenarioCredentials(&server, &.{serverRsaPssSignedCertDer()}, signer.signer());
        var sh_out: [256]u8 = undefined;
        _ = try acceptWithSignatureOffersForTest(
            &server,
            &.{.rsa_pss_rsae_sha256},
            &.{.ecdsa_secp256r1_sha256},
            &sh_out,
        );
        var flight_out: [4096]u8 = undefined;
        try testing.expectError(
            error.NoCommonSignatureScheme,
            server.sendServerFlight(&flight_out),
        );
    }
}

// RFC 8446 §4.2.3, §4.4.2.2, §4.4.3 — the default ClientHello offers the
// RSASSA-PSS certificate schemes, and a client completes a handshake with a
// server whose certificate is signed with RSASSA-PSS.
test "client accepts an RSASSA-PSS-signed server certificate by default" {
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;

    var signer: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer signer.deinit();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 1_800_000_000,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    var client_out: [2048]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    try setScenarioCredentials(&server, &.{serverRsaPssSignedCertDer()}, signer.signer());
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    server.completeWrite();
    try client.processServerHello(sh_record[frame.header_len..]);

    const flight_record = (try server.sendServerFlight(&server_out)).?;
    const event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
}

// RFC 8446 §4.2.3, §4.4.2.2 — a client that excludes PSS certificate schemes
// rejects a PSS-signed certificate even if a peer sends it anyway.
test "client rejects an excluded RSASSA-PSS-signed server certificate" {
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;

    var signer: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer signer.deinit();
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloWithSignatureOffersForTest(
        &ch_buf,
        client_keypair,
        &.{.rsa_pss_rsae_sha256},
        &.{.ecdsa_secp256r1_sha256},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    try setScenarioCredentials(&server, &.{serverRsaPssSignedCertDer()}, signer.signer());
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &server_out,
    );
    server.completeWrite();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = null,
        .now_sec = 1_800_000_000,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    injectClientHelloForTest(&client, ch);
    try client.processServerHello(sh_record[frame.header_len..]);

    // Fault injection: emit a chain that the client explicitly excluded. The
    // server's own selection check is tested separately; this isolates the
    // client's certificate policy from that server-side refusal.
    server.core.phase.wait_flight.offered_cert_signature_schemes.insert(
        .rsa_pss_rsae_sha256,
    );
    const flight_record = (try server.sendServerFlight(&server_out)).?;
    var client_out: [1024]u8 = undefined;
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        client.handleRecord(server_out[0..flight_record.len], &client_out),
    );
}

fn unsupportedSignatureChainForTest(out: []u8) []const u8 {
    const source = serverEcdsaCertDer();
    assert(source.len <= out.len);
    @memcpy(out[0..source.len], source);
    // Both AlgorithmIdentifier fields become ECDSA-SHA224, which RFC 8446
    // §4.2.3 does not assign a TLS 1.3 certificate signature scheme.
    const ecdsa_sha256_oid = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
    var replacements: u8 = 0;
    for (0..source.len - ecdsa_sha256_oid.len + 1) |index| {
        if (!mem.eql(u8, out[index..][0..ecdsa_sha256_oid.len], &ecdsa_sha256_oid)) continue;
        out[index + ecdsa_sha256_oid.len - 1] = 0x01;
        replacements += 1;
    }
    assert(replacements == 2);
    return out[0..source.len];
}

// RFC 8446 §4.2.3, §4.4.2.2 — malformed DER and unsupported chain signature
// algorithms fail when a credential generation is constructed, not per accept.
test "Credentials.init: invalid and unsupported chains fail at construction" {
    try testing.expectEqual(2, @sizeOf(signature.OfferedCertificateSchemes));
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    try testing.expectError(
        error.EmptyCertificateChain,
        Credentials.init(.init(&.{}), signer.signer()),
    );
    try testing.expectError(
        error.InvalidCertificate,
        Credentials.init(.singleCert("not-a-der-cert"), signer.signer()),
    );
    var unsupported_buf: [2048]u8 = undefined;
    const unsupported = unsupportedSignatureChainForTest(&unsupported_buf);
    try testing.expectError(
        error.UnsupportedCertificateSignatureAlgorithm,
        Credentials.init(.singleCert(unsupported), signer.signer()),
    );

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    try testing.expectError(error.EmptyCertificateChain, setScenarioCandidates(&server, &.{}));
}

// RFC 8446 §4.2.3, §4.4.2.2 — the retained bitset is sufficient for repeated
// accepts. Destroying the DER after construction makes any per-connection parse
// fail this test, while Certificate encoding still copies the caller's bytes.
test "Credentials: repeated accepts do not parse certificate DER" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var der_buf: [2048]u8 = undefined;
    const source = serverEcdsaCertDer();
    @memcpy(der_buf[0..source.len], source);
    const credentials: Credentials = try .init(
        .singleCert(der_buf[0..source.len]),
        signer.signer(),
    );
    const server_config: ServerConfig = .{ .credentials = .{ .single = credentials } };
    var validation_keypairs: KeyPairs = try .init(try .generate());
    defer validation_keypairs.secureZero();
    try server_config.validate(&validation_keypairs);
    @memset(der_buf[0..source.len], 0);
    try server_config.validate(&validation_keypairs);

    for (0..2) |_| {
        var server: ServerHandshake = .init(server_config, try testConfig(try .generate()));
        defer server.deinit();
        var hello_out: [256]u8 = undefined;
        _ = try acceptWithSignatureSchemesForTest(
            &server,
            &.{.ecdsa_secp256r1_sha256},
            &hello_out,
        );
        var flight_out: [4096]u8 = undefined;
        try testing.expect((try server.sendServerFlight(&flight_out)) != null);
        server.completeWrite();
    }
}

// RFC 8446 §4.4.3 — an explicitly loaded key cannot bypass approved-only
// CertificateVerify policy when the peer offers both Ed25519 and ECDSA.
test "sendServerFlight: approved-only refuses an explicit Ed25519 credential" {
    if (!capabilities.approved_only) return error.SkipZigTest;
    var signer: signature.PrivateKey = try .fromDer(.ed25519, ed25519Pkcs8Der());
    defer signer.deinit();
    const credentials: Credentials = try .init(
        .singleCert(ed25519CertDer()),
        signer.signer(),
    );
    var server: ServerHandshake = .init(
        .{ .credentials = .{ .single = credentials } },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    var hello_out: [256]u8 = undefined;
    _ = try acceptWithSignatureOffersForTest(
        &server,
        &.{ .ecdsa_secp256r1_sha256, .ed25519 },
        null,
        &hello_out,
    );
    try testing.expectError(
        error.NoCommonSignatureScheme,
        server.core.selectCredentials(&.{credentials}),
    );
    var flight_out: [4096]u8 = undefined;
    try testing.expectError(
        error.NoCommonSignatureScheme,
        server.sendServerFlight(&flight_out),
    );
}

fn expectServerNameCredentialForTest(
    configured: ConfiguredCredentials,
    imperative: ?Credentials,
    server_name: ?[]const u8,
    expected_der: []const u8,
) !void {
    var server: ServerHandshake = .init(
        .{ .credentials = if (imperative == null) configured else .none },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, server_name, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var hello_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(record[0 .. frame.header_len + ch.len], &hello_out);
    // SNI must not borrow the caller's reusable ClientHello record storage.
    @memset(record[0 .. frame.header_len + ch.len], 0xaa);
    if (server_name) |name|
        try testing.expectEqualStrings(name, server.clientServerName().?);
    if (imperative) |credentials|
        try server.setServerCredentials(.{ .single = credentials });
    var flight_rx = try peer_layer.fromServerTx(&server);
    defer flight_rx.deinit();
    var flight_out: [4096]u8 = undefined;
    const flight = (try server.sendServerFlight(&flight_out)).?;
    var leaf_buf: [2048]u8 = undefined;
    const leaf = try leafCertificateFromFlightForTest(flight, &flight_rx, &leaf_buf);
    try testing.expectEqualSlices(u8, expected_der, leaf);
}

// RFC 6066 §3 and RFC 1035 §2.3.3 — retained HostName selection ignores ASCII
// case after ClientHello; absent and unmatched names both use the fallback.
test "ConfiguredCredentials: SNI selects two credentials and a fallback" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const credential_a: Credentials = try .init(.singleCert(serverEcdsaCertDer()), signer.signer());
    const credential_b: Credentials = try .init(.singleCert(testCertDer()), signer.signer());
    const entries = [_]ServerHandshake.ServerNameCredential{
        .{ .server_name = "a.example", .credentials = credential_a },
        .{ .server_name = "b.example", .credentials = credential_b },
    };
    const configured: ConfiguredCredentials = .{ .by_server_name = .{
        .entries = &entries,
        .fallback = credential_a,
    } };
    try expectServerNameCredentialForTest(configured, null, "a.example", serverEcdsaCertDer());
    try expectServerNameCredentialForTest(configured, null, "A.EXAMPLE", serverEcdsaCertDer());
    try expectServerNameCredentialForTest(configured, null, "b.example", testCertDer());
    try expectServerNameCredentialForTest(configured, null, "other.example", serverEcdsaCertDer());
    try expectServerNameCredentialForTest(configured, null, null, serverEcdsaCertDer());
    try expectServerNameCredentialForTest(.none, credential_b, "b.example", testCertDer());
}

// RFC 8446 §4.4.3 — reproduce #208: an ECDSA credential must not answer an
// RSA-PSS-only offer with an ECDSA CertificateVerify.
test "sendServerFlight: RSA-only offer gets handshake_failure" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    try setScenarioCredentials(&server, &.{serverEcdsaCertDer()}, signer.signer());
    var sh_out: [256]u8 = undefined;
    const accepted = acceptWithSignatureSchemesForTest(
        &server,
        &.{.rsa_pss_rsae_sha256},
        &sh_out,
    );

    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256)) {
        try testing.expectError(error.NoCommonSignatureScheme, accepted);
        try testing.expectEqual(
            alert.Description.handshake_failure,
            alert.alertForError(error.NoCommonSignatureScheme).?,
        );
        var alert_out: [64]u8 = undefined;
        const alert_record = try server.sendAlert(.handshake_failure, &alert_out);
        const received = try alert.parse(alert_record[frame.header_len..]);
        try testing.expectEqual(.fatal, received.level);
        try testing.expectEqual(.handshake_failure, received.description);
        return;
    }
    _ = try accepted;

    var flight_rx = try peer_layer.fromServerTx(&server);
    defer flight_rx.deinit();
    var flight_out: [4096]u8 = undefined;
    const failure: FlightError = if (server.sendServerFlight(&flight_out)) |record| {
        // The original #208 path reached this assertion with an ECDSA
        // CertificateVerify for the RSA-PSS-only offer.
        try testing.expectEqual(
            SignatureScheme.ecdsa_secp256r1_sha256,
            try certificateVerifySchemeForTest(record.?, &flight_rx),
        );
        return error.UnofferedCertificateVerifyEmitted;
    } else |err| err;
    try testing.expectEqual(error.NoCommonSignatureScheme, failure);
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(failure).?,
    );

    var alert_rx = try peer_layer.fromServerTx(&server);
    defer alert_rx.deinit();
    var alert_out: [64]u8 = undefined;
    const alert_record = try server.sendAlert(.handshake_failure, &alert_out);
    var alert_wire: [64]u8 = undefined;
    @memcpy(alert_wire[0..alert_record.len], alert_record);
    const dec = try alert_rx.decrypt(alert_wire[0..alert_record.len]);
    const received = try alert.parse(dec.content);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.handshake_failure, received.description);
}

// RFC 8446 §4.4.3 — the server selects the credential's scheme from the
// client's offer, including when an unusable scheme appears first.
test "sendServerFlight: mixed signature offer selects the credential scheme" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try acceptWithSignatureSchemesForTest(
        &server,
        &.{ .rsa_pss_rsae_sha256, .ecdsa_secp256r1_sha256 },
        &sh_out,
    );

    var flight_rx = try peer_layer.fromServerTx(&server);
    defer flight_rx.deinit();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &flight_out,
    );
    try testing.expectEqual(
        SignatureScheme.ecdsa_secp256r1_sha256,
        try certificateVerifySchemeForTest(flight_record, &flight_rx),
    );
}

// RFC 8446 §4.2.3 — an explicit RSA-PSS-SHA512 credential remains valid when
// the client offers it beside a backend-advertised ECDSA scheme.
test "sendServerFlight: offered RSA-PSS-SHA512 matches its credential" {
    if (capabilities.approved_only) return error.SkipZigTest;
    var signer: signature.PrivateKey = try .fromPem(
        .rsa_pss_rsae_sha512,
        serverRsaPssKeyPem(),
    );
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try acceptWithSignatureSchemesForTest(
        &server,
        &.{ .ecdsa_secp256r1_sha256, .rsa_pss_rsae_sha512 },
        &sh_out,
    );

    var flight_rx = try peer_layer.fromServerTx(&server);
    defer flight_rx.deinit();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverRsaPssCertDer()},
        signer.signer(),
        &plaintext,
        &flight_out,
    );
    try testing.expectEqual(
        SignatureScheme.rsa_pss_rsae_sha512,
        try certificateVerifySchemeForTest(flight_record, &flight_rx),
    );
}

test "sendServerFlight: client processes CertificateVerify and Finished" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "ztls.server.test",
        &.{"h2"},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    server.core.alpn = &.{"h2"};
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer_api,
        &plaintext,
        &flight_out,
    );

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.alpn = &.{"h2"};
    client.core.policy.insecure_no_chain_anchor = true;
    injectClientHelloForTest(&client, ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    const dec = try client.rx.decrypt(flight_out[0..flight_record.len]);
    try client.processFlight(dec.content, client.core.policy);
    try testing.expectEqual(.send_finished, client.state());
    try testing.expectEqualStrings("h2", client.selectedAlpnProtocol().?);
}

test "processClientFinished: verifies Finished and installs app keys" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| blk: {
            var client_finished_key = s.clientFinishedKey();
            defer client_finished_key.secureZero();
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, fin, &fin_wire);
    try server.processClientFinished(fin_wire[0..fin_record.len]);
    try testing.expectEqual(.connected, server.state());
    try testing.expectEqual(@as(u64, 0), server.rx.seq);
    try testing.expectEqual(@as(u64, 0), server.tx.seq);
}

fn advanceToClientFinishedForTest(server: *ServerHandshake) !void {
    const keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    _ = try sendTestFlight(server, &out);
}

// RFC 8446 §4.4.4 and §6.2 — Finished is last, with no substitute message.
test "public Finished paths reject trailing and non-Finished handshake messages" {
    const placements: []const enum { trailing, replacement } = &.{ .trailing, .replacement };
    const entries: []const enum { direct, record } = &.{ .direct, .record };
    for (placements) |placement| {
        for (entries) |entry| {
            var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
            defer server.deinit();
            try advanceToClientFinishedForTest(&server);
            var plain: [64]u8 = undefined;
            const fin = switch (server.core.suite) {
                inline .sha256, .sha384 => |*s| blk: {
                    var client_finished_key = s.clientFinishedKey();
                    defer client_finished_key.secureZero();
                    const th = s.transcript.peek();
                    break :blk try finished.encode(
                        @TypeOf(s.transcript),
                        &plain,
                        &client_finished_key.data,
                        &th,
                    );
                },
                else => unreachable,
            };
            const offset: usize = switch (placement) {
                .trailing => fin.len,
                .replacement => 0,
            };
            // A complete KeyUpdate is illegal in either position.
            const update = [_]u8{ @backingInt(HandshakeType.key_update), 0, 0, 1, 0 };
            @memcpy(plain[offset..][0..update.len], &update);
            var client_tx = try peer_layer.fromServerRx(&server);
            defer client_tx.deinit();
            var wire_record: [128]u8 = undefined;
            const record = try client_tx.encrypt(
                .handshake,
                plain[0 .. offset + update.len],
                &wire_record,
            );
            var out: [128]u8 = undefined;
            const result: HandleError!void = switch (entry) {
                .direct => server.processClientFinished(wire_record[0..record.len]),
                .record => blk: {
                    _ = server.handleRecord(
                        wire_record[0..record.len],
                        &out,
                    ) catch |err| break :blk err;
                    break :blk {};
                },
            };
            const failure: HandleError = if (result) |_| {
                return error.TestExpectedError;
            } else |err| err;
            try testing.expectEqual(error.UnexpectedMessage, failure);
            try testing.expectEqual(.wait_client_finished, server.state());
            var peer = try peer_layer.fromServerTx(&server);
            defer peer.deinit();
            const response = try server.sendAlert(alert.alertForError(failure).?, &out);
            const decoded = try peer.decrypt(out[0..response.len]);
            try testing.expectEqual(.alert, decoded.content_type);
            const received = try alert.parse(decoded.content);
            try testing.expectEqual(.fatal, received.level);
            try testing.expectEqual(.unexpected_message, received.description);
        }
    }
}

// RFC 7301 §3.2 — disjoint ALPN lists require no_application_protocol.
test "handleRecord: rejects disjoint ALPN offers with the required alert" {
    const keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, keypair.public_key, null, &.{"h2"});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    server.core.alpn = &.{"http/1.1"};
    var out: [512]u8 = undefined;
    const result = server.handleRecord(record[0 .. frame.header_len + ch.len], &out);
    const failure: HandleError = if (result) |_| return error.TestExpectedError else |err| err;
    try testing.expectEqual(error.NoApplicationProtocol, failure);
    try testing.expectEqual(.wait_ch, server.state());
    const response = try server.sendAlert(alert.alertForError(failure).?, &out);
    const alert_header = try frame.parseHeader(response);
    try testing.expectEqual(.alert, alert_header.content_type);
    const received = try alert.parse(response[frame.header_len..]);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.no_application_protocol, received.description);
}

// RFC 8446 §4.4.2.2 — an unsupported client key fails before CertificateVerify.

// RFC 8446 §4.4.4 — the server must reject a client Finished with a bad
// verify_data MAC. Regression for the NEGATIVE_SPACE gap: bad-ClientFinished
// negative tests were partial.
test "processClientFinished: rejects bad verify_data" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| blk: {
            var client_finished_key = s.clientFinishedKey();
            defer client_finished_key.secureZero();
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    // Tamper one byte of the verify_data (after the 4-byte handshake header).
    var tampered: [64]u8 = undefined;
    @memcpy(tampered[0..fin.len], fin);
    tampered[5] ^= 0xff;

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, tampered[0..fin.len], &fin_wire);
    try testing.expectError(
        error.InvalidVerifyData,
        server.processClientFinished(fin_wire[0..fin_record.len]),
    );
    try testing.expectEqual(.wait_client_finished, server.state());
}

// RFC 8446 §4.5 — if the server declined 0-RTT (or no 0-RTT was offered),
// the client MUST NOT send EndOfEarlyData. The server must reject an
// unexpected EOED. Regression for the H5b Q3 coverage gap: the server's
// flight-walk rejects any non-Finished handshake type when no client auth is
// configured.
test "processClientFinished: rejects EndOfEarlyData when 0-RTT was not accepted" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);
    try testing.expect(server.early_rx == null);

    // Craft an EndOfEarlyData handshake message (type 0x05, 3-byte zero length).
    const eoed = [_]u8{ 0x05, 0x00, 0x00, 0x00 };
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var eoed_wire: [128]u8 = undefined;
    const eoed_record = try client_tx.encrypt(.handshake, &eoed, &eoed_wire);
    try testing.expectError(
        error.UnexpectedMessage,
        server.processClientFinished(eoed_wire[0..eoed_record.len]),
    );
    try testing.expectEqual(.wait_client_finished, server.state());
}

// RFC 8446 §4.1.2 — TLS 1.3 has no renegotiation; a second ClientHello is an
// unexpected_message after the first ClientHello.
test "handleRecord: rejects second plaintext ClientHello before Finished" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(ch_record[0 .. frame.header_len + ch.len], &sh_out),
    );

    var peer = try peer_layer.fromServerTx(&server);
    defer peer.deinit();
    const rec = try server.sendAlert(.unexpected_message, &sh_out);
    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(.alert, dec.content_type);
    const a = try alert.parse(dec.content);
    try testing.expectEqual(.unexpected_message, a.description);
}

// RFC 8446 §4.1.2 — a protected ClientHello after connection establishment is
// still renegotiation and must be rejected.
test "handleRecord: rejects protected ClientHello after connected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const client_hello_type = @backingInt(HandshakeType.client_hello);
    const renegotiate = [_]u8{ client_hello_type, 0x00, 0x00, 0x00 };
    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, &renegotiate, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );

    var peer = try peer_layer.fromServerTx(&server);
    defer peer.deinit();
    const rec = try server.sendAlert(.unexpected_message, &out);
    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(.alert, dec.content_type);
    const a = try alert.parse(dec.content);
    try testing.expectEqual(.unexpected_message, a.description);
}

// RFC 8446 §4.6.3 — KeyUpdate is post-handshake only.
test "handleRecord: rejects client KeyUpdate before Finished" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
    try testing.expectEqual(.wait_client_finished, server.state());
}

// RFC 8446 §4.6.3, §5.2 — RX state is independent from an outstanding TX
// record; a KeyUpdate request ratchets RX without changing TX.
test "receiveRecord: RX progresses while a server TX record is pending" {
    var server = try connectedTestServer();
    defer server.deinit();

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    var server_out: [64]u8 = undefined;
    _ = try server.sendApplicationData("blocked", &server_out);
    const tx_before = server.txKtlsInfo();

    var peer_out: [128]u8 = undefined;
    const app = try client_tx.encrypt(.application_data, "ping", &peer_out);
    var app_record: [64]u8 = undefined;
    @memcpy(app_record[0..app.len], app);
    const app_event = try server.receiveRecord(app_record[0..app.len]);
    try testing.expectEqualSlices(u8, "ping", app_event.application_data);

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const update = try client_tx.encrypt(.handshake, &ku, &peer_out);
    var update_record: [64]u8 = undefined;
    @memcpy(update_record[0..update.len], update);
    const update_event = try server.receiveRecord(update_record[0..update.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, update_event.key_update);
    try testing.expectEqual(tx_before, server.txKtlsInfo());

    try testing.expectError(
        error.PendingWrite,
        server.handleRecord(update_record[0..update.len], &server_out),
    );
}

// RFC 8446 §4.6.3, §5.3 — Linux kTLS supplies one decrypted record and owns
// its sequence number. The server still validates KeyUpdate and ratchets RX.
test "receiveKtlsRecord: server processes kernel-decrypted records" {
    var server = try connectedTestServer();
    defer server.deinit();

    const rx_before = server.rxKtlsInfo();
    const tx_before = server.txKtlsInfo();
    var app = "ping".*;
    const app_event = try server.receiveKtlsRecord(.application_data, &app);
    try testing.expectEqualSlices(u8, "ping", app_event.application_data);
    try testing.expectEqual(rx_before, server.rxKtlsInfo());

    var update = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const update_event = try server.receiveKtlsRecord(.handshake, &update);
    try testing.expectEqual(KeyUpdateRequest.update_requested, update_event.key_update);
    try testing.expectEqual(tx_before, server.txKtlsInfo());
    const rx_after = server.rxKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_before.key[0..rx_before.key_len],
        rx_after.key[0..rx_after.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_after.rec_seq);
    try testing.expect(server.hasPendingKeyUpdateResponse());
    var blocked_out: [max_out_len]u8 = undefined;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        server.sendPreparedApplicationData("blocked".len, &blocked_out),
    );
    try server.ratchetKtlsTx(.update_not_requested);
    try testing.expect(!server.hasPendingKeyUpdateResponse());
}

// RFC 8446 §4.6.3 — an external record layer sends KeyUpdate under the old TX
// key, then asks the engine to derive the next epoch before later records.
test "ratchetKtlsTx: server advances only an idle TX epoch" {
    var server = try connectedTestServer();
    defer server.deinit();

    const tx_before = server.txKtlsInfo();
    const rx_before = server.rxKtlsInfo();
    try server.ratchetKtlsTx(.update_requested);
    const tx_after = server.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_before.key[0..tx_before.key_len],
        tx_after.key[0..tx_after.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &tx_after.rec_seq);
    try testing.expectEqual(rx_before, server.rxKtlsInfo());

    try testing.expect(!server.hasPendingWrite());
    var out: [64]u8 = undefined;
    _ = try server.sendApplicationData("pending", &out);
    try testing.expect(server.hasPendingWrite());
    try testing.expectError(error.PendingWrite, server.ratchetKtlsTx(.update_not_requested));
    server.completeWrite();
    try testing.expect(!server.hasPendingWrite());
}

// RFC 8446 §4.6.3 — a client KeyUpdate(update_requested) ratchets the
// server receive key and elicits a server KeyUpdate(update_not_requested),
// encrypted under the old send key. The event surfaces as `.key_update`
// carrying both epoch changes and the response record.
test "handleRecord: client KeyUpdate(update_requested) ratchets rx and responds" {
    var server = try connectedTestServer();
    defer server.deinit();
    const rx_ktls_0 = server.rxKtlsInfo();
    const tx_ktls_0 = server.txKtlsInfo();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var server_tx_old = try peer_layer.fromServerTx(&server);
    defer server_tx_old.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    var out: [64]u8 = undefined;
    const ev = try server.handleRecord(rx_buf[0..ku_wire.len], &out);

    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(true, ev.key_update.tx);
    const resp = ev.key_update.response.?;
    var resp_buf: [64]u8 = undefined;
    @memcpy(resp_buf[0..resp.len], resp);
    const dec = try server_tx_old.decrypt(resp_buf[0..resp.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    }, dec.content);
    server.completeWrite();
    const rx_ktls_1 = server.rxKtlsInfo();
    const tx_ktls_1 = server.txKtlsInfo();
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

    var client_tx_1 = try peer_layer.fromServerRx(&server);
    defer client_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try client_tx_1.encrypt(.application_data, "after", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev_after = try server.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "after", ev_after.application_data);
}

// RFC 8446 §4.6.3 — update_not_requested only ratchets the receive key.
// The event surfaces as `.key_update` with rx=true, tx=false, response=null.
test "handleRecord: client KeyUpdate(update_not_requested) ratchets rx only" {
    var server = try connectedTestServer();
    defer server.deinit();
    const rx_ktls_0 = server.rxKtlsInfo();
    const tx_ktls_0 = server.txKtlsInfo();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    var out: [64]u8 = undefined;
    const ev = try server.handleRecord(rx_buf[0..ku_wire.len], &out);

    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(false, ev.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);

    // RX material changed; TX material unchanged.
    const rx_ktls_1 = server.rxKtlsInfo();
    const tx_ktls_1 = server.txKtlsInfo();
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

    var client_tx_1 = try peer_layer.fromServerRx(&server);
    defer client_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try client_tx_1.encrypt(.application_data, "after", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev_after2 = try server.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "after", ev_after2.application_data);
}

// RFC 8446 §4.6.3 — server KeyUpdate is encrypted under the old send key, then ratchets.
test "sendKeyUpdate: server-initiated KeyUpdate encrypts under old key then ratchets tx" {
    var server = try connectedTestServer();
    defer server.deinit();
    const tx_ktls_0 = server.txKtlsInfo();
    var peer_rx_old = try peer_layer.fromServerTx(&server);
    defer peer_rx_old.deinit();
    var out: [64]u8 = undefined;
    const rec = try server.sendKeyUpdate(&out, .update_requested);
    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer_rx_old.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    }, dec.content);
    const tx_ktls_1 = server.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &tx_ktls_1.rec_seq);
    try testing.expectError(error.PendingWrite, server.sendKeyUpdate(&out, .update_requested));
    server.completeWrite();
}

// RFC 8446 §4.6.3, §7.2 — after a self-initiated sendKeyUpdate(.update_requested),
// TX ratchets inside that call. When the peer's response KeyUpdate(update_not_requested)
// arrives, the event surfaces rx=true, tx=false, response=null.
test "handleRecord: self-initiated sendKeyUpdate response surfaces rx only" {
    var server = try connectedTestServer();
    defer server.deinit();
    const tx_ktls_0 = server.txKtlsInfo();

    // Self-initiated KeyUpdate: TX ratchets inside the call.
    var out: [64]u8 = undefined;
    _ = try server.sendKeyUpdate(&out, .update_requested);
    server.completeWrite();
    const tx_ktls_1 = server.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));

    // Peer responds with KeyUpdate(update_not_requested) under the peer's
    // next TX key (which mirrors our next RX key). Build a mirror of our
    // pre-ratchet RX, then ratchet it to produce the peer's response.
    var peer_tx = try peer_layer.fromServerRx(&server);
    defer peer_tx.deinit();
    const ku_nr = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try peer_tx.encrypt(.handshake, &ku_nr, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);

    const ev = try server.handleRecord(rx_buf[0..ku_wire.len], &out);
    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(false, ev.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);

    // RX material changed again (second ratchet).
    const rx_ktls_1 = server.rxKtlsInfo();
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_ktls_1.rec_seq);
}

// RFC 8446 §5.1 — a KeyUpdate must align with a record boundary.
test "handleRecord: KeyUpdate not at record boundary is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    const ku_t = @backingInt(HandshakeType.key_update);
    const ku_nr = @backingInt(KeyUpdateRequest.update_not_requested);
    const two = [_]u8{
        ku_t, 0x00, 0x00, 0x01, ku_nr,
        ku_t, 0x00, 0x00, 0x01, ku_nr,
    };
    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, &two, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §4.6.3 — KeyUpdateRequest only defines values 0 and 1.
test "handleRecord: invalid client KeyUpdate request is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const invalid_ku = [_]u8{ @backingInt(HandshakeType.key_update), 0x00, 0x00, 0x01, 0x02 };
    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, &invalid_ku, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.IllegalParameter,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §5.1 — an encrypted handshake record still must contain a handshake message.
test "handleRecord: zero-length encrypted handshake is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, "", &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §5.4 — all-zero TLSInnerPlaintext has no content type and maps to
// unexpected_message.
test "handleRecord: all-zero inner plaintext maps to unexpected_message" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    var wire_buf: [64]u8 = undefined;
    const wire_rec = try encryptAllZeroInnerForTest(&client_tx, 3, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );

    var peer = try peer_layer.fromServerTx(&server);
    defer peer.deinit();
    const alert_record = try server.sendAlert(.unexpected_message, &out);
    var alert_buf: [64]u8 = undefined;
    @memcpy(alert_buf[0..alert_record.len], alert_record);
    const dec = try peer.decrypt(alert_buf[0..alert_record.len]);
    try testing.expectEqual(.alert, dec.content_type);
    const a = try alert.parse(dec.content);
    try testing.expectEqual(.unexpected_message, a.description);
}

// RFC 8446 §5.2, Appendix A — connected endpoints accept application data,
// KeyUpdate, and alerts; other protected content types are unexpected records.
test "handleRecord: illegal post-handshake inner content type is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.change_cipher_spec, "", &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedRecord,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §5.1 — empty application-data records must not reset the
// KeyUpdate flood counter; otherwise an attacker can interleave empty
// records to bypass the cap.
test "handleRecord: empty application data does not reset post-handshake flood counter" {
    var server = try connectedTestServer();
    defer server.deinit();
    server.post_handshake_count = 7;

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const app_record = try client_tx.encrypt(.application_data, "", &rec_buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..app_record.len], app_record);
    var out: [64]u8 = undefined;
    const ev = try server.handleRecord(rx_buf[0..app_record.len], &out);
    try testing.expectEqualSlices(u8, "", ev.application_data);
    try testing.expectEqual(@as(u8, 7), server.post_handshake_count);
}

// RFC 8446 §4.6.3 — the KeyUpdate flood cap fires after more than
// max_post_handshake_messages consecutive post-handshake messages.
test "handleRecord: KeyUpdate flood is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var out: [64]u8 = undefined;

    const H = hkdf.HkdfSha256;
    var client_secret: H.TrafficSecret = switch (server.core.suite) {
        .sha256 => |s| s.clientAppSecret().*,
        .sha384 => unreachable,
        else => unreachable,
    };

    var i: usize = 0;
    const result = while (i < max_post_handshake_messages + 1) : (i += 1) {
        var client_tx = try H.makeRecordLayer(.aes_128_gcm_sha256, client_secret);
        defer client_tx.deinit();
        const ku = [_]u8{
            @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
            @backingInt(KeyUpdateRequest.update_not_requested),
        };
        var ku_buf: [64]u8 = undefined;
        const ku_wire = try client_tx.encrypt(.handshake, &ku, &ku_buf);
        var rx_buf: [64]u8 = undefined;
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);
        client_secret = H.nextTrafficSecret(client_secret);
        _ = server.handleRecord(rx_buf[0..ku_wire.len], &out) catch |e| break e;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);
}

// RFC 8446 §4.6.3, §5.1 — the KeyUpdate flood cap must fire even when
// empty application-data records are interleaved between KeyUpdates.
test "handleRecord: KeyUpdate flood cap fires despite empty app-data interleaving" {
    var server = try connectedTestServer();
    defer server.deinit();
    var out: [64]u8 = undefined;

    var peer_tx = try peer_layer.fromServerRx(&server);
    defer peer_tx.deinit();

    var i: usize = 0;
    const result = while (i < max_post_handshake_messages + 1) : (i += 1) {
        const ku = [_]u8{
            @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
            @backingInt(KeyUpdateRequest.update_not_requested),
        };
        var ku_buf: [64]u8 = undefined;
        const ku_wire = try peer_tx.encrypt(.handshake, &ku, &ku_buf);
        var rx_buf: [64]u8 = undefined;
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);

        _ = server.handleRecord(rx_buf[0..ku_wire.len], &out) catch |e| break e;

        const next_peer_tx: RecordLayer = try peer_layer.fromServerRx(&server);
        peer_tx.deinit();
        peer_tx = next_peer_tx;
        var app_buf: [32]u8 = undefined;
        const app_wire = try peer_tx.encrypt(.application_data, "", &app_buf);
        @memcpy(rx_buf[0..app_wire.len], app_wire);
        _ = server.handleRecord(rx_buf[0..app_wire.len], &out) catch |e| break e;

        const cloned = try peer_tx.clone();
        peer_tx.deinit();
        peer_tx = cloned;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);
}

// ---------------------------------------------------------------------------
// EstablishedSession extraction (#115)
// ---------------------------------------------------------------------------

// #115, #275 — the established session must stay compact: pool users keep one
// ServerHandshake per worker and one EstablishedSession per live connection.
// #275 shrank the session to the two directional layers plus application
// secrets: 176 B on OpenSSL (was 808 B), 1,328 B on AWS-LC, 1,312 B on
// BoringSSL, and 1,104 B on native aarch64 (1,408 B on native x86_64, where
// crypto's AES-GCM key cache is 576 B aligned to 64). #281 adds the exporter
// secret: 224 B on OpenSSL, 1,376 B on AWS-LC, 1,360 B on BoringSSL, and
// 1,216 B on native aarch64. Review arithmetic rounds native x86_64 to 1,472 B.
// #269 removed the inline
// 2,594-byte leaf public key from `handshake_core.Server.Phase`, shrinking the
// engine by 2,344 B on every libcrypto lane. Keep the strong ratio on every
// backend: 3 on aarch64 native (1,104 / 3,536 = 3.20x), 2 on x86_64 native
// (1,408 / 4,032 = 2.86x) like the other inline-context backends.
test "EstablishedSession: struct stays compact against the handshake engine" {
    const ratio: usize = switch (backend.active) {
        .openssl, .@"openssl-approved" => 9,
        .@"aws-lc", .@"aws-lc-approved", .boringssl => 2,
        .native => if (builtin.cpu.arch == .x86_64) 2 else 3,
    };
    comptime assert(@sizeOf(EstablishedSession) * ratio < @sizeOf(ServerHandshake));
}

fn expectSameEstablishedEvent(expected: Event, actual: Event) !void {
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
        .none, .closed, .write => {},
        // The server receive path cannot produce a ticket (§4.6.1).
        .new_session_ticket => unreachable,
    }
}

// #138, #275 — per-connection memory is a published consumer number (handoff
// holds one EstablishedSession per live connection), so these structs must
// not grow by accident. The HMAC pad states for the key schedule are
// stack-local to one derivation and never land in them. Ceilings are the
// sizes measured at the #138 change on aarch64-linux: OpenSSL 3.6.4,
// AWS-LC 5.9.0, BoringSSL 0.20260803.0. A deliberate growth updates them.
// #161 added 16 bytes to ServerHandshake (PskEntry.alpn). #236 added bounded
// SNI ownership while removing the phase-local borrowed slices (+128 bytes).
// The suite gained the two handshake traffic secrets (+96 bytes) so the step
// core can hand them out; the ceilings move with it deliberately. #245 raised
// crypto_max_pub_key from 1024 to 2592 for ML-DSA-87 leaf keys (+1568 on the
// server's retained peer key). #258 added the standalone KEM policy slice and
// two retained peer-share slots (+40 bytes with this layout). #270 removed the
// inline 16,386-byte client-flight fragment buffer in favor of a 64-byte
// no-reassembly fallback (-16,320 bytes with this layout). #275 replaced the
// bidirectional RecordLayer with directional 32-byte OpenSSL contexts and the
// full Suite with 98-byte AppSecrets (server -168 B, established -632 B on
// OpenSSL; native sizes follow the crypto package's 464-byte aarch64 / 576-byte
// x86_64 AeadContext).
// #271 moved the client's selected ALPN to the caller's offered slice,
// dropping the 256-byte inline buffer from ClientHandshake (4,976 -> 4,720
// OpenSSL, 6,528 -> 6,272 native), and added EstablishedClientSession (224
// OpenSSL, 1,376 AWS-LC, 1,360 BoringSSL, 1,152 native). #269 removed the
// 2,594-byte LeafPublicKey from both phase unions and phase-scoped the client
// KEM keys: ServerHandshake 4,760 -> 2,416 and ClientHandshake 4,720 -> 2,104
// on OpenSSL (AWS-LC 4,144/3,832, BoringSSL 4,112/3,800, native 3,872/3,696),
// and `handshake_core.Server` 4,408 -> 2,064 (native 4,448 -> 2,112).
// #274 replaced the flat eight-secret HashArm with a tagged handshake /
// application epoch (`Suite` 616 -> 472 OpenSSL and AWS-LC, 608 -> 464
// BoringSSL, 656 -> 512 native), self-described peer-share storage instead of
// a parsed-share array, the offered-signature bitset, and the single policy
// copy: ServerHandshake 2,416 -> 2,080 OpenSSL (AWS-LC 3,808, BoringSSL
// 3,776, native 3,536), ClientHandshake 2,104 -> 1,768 OpenSSL (AWS-LC
// 3,496, BoringSSL 3,464, native 3,360), and `handshake_core.Server`
// 2,064 -> 1,728 OpenSSL (AWS-LC 1,728, BoringSSL 1,720, native 1,776).
// #281 retains the exporter secret in each application epoch: Suite +48 B,
// AppSecrets 98 -> 146 B, and ClientAppSecrets 148 -> 196 B. Peer-leaf
// retention adds 8 B to the libcrypto client layouts. The caller leaf-policy
// pointer adds 16 B with alignment.
test "per-connection structs stay within their measured sizes" {
    const Ceiling = struct {
        server: usize,
        core_server: usize,
        established: usize,
        client: usize,
        established_client: usize,
        suite: usize,
        record_tx: usize,
        record_rx: usize,
    };
    // Native x86_64 carries crypto's 576-byte, 64-byte-aligned AES-GCM key
    // cache on each directional record layer (vs 496 B aligned to 16 on
    // aarch64, where CachedKey embeds the 16 B xi prefix and spacer for
    // in-place unroll8): Tx/Rx are 640 B on x86_64 vs 528 B on aarch64.
    // Measured sizes, Zig 0.17.1 Linux.
    const native_ceiling: Ceiling = switch (builtin.cpu.arch) {
        .x86_64 => .{
            .server = 4096,
            .core_server = 1840,
            .established = 1472,
            .client = 3912,
            .established_client = 1648,
            .suite = 560,
            .record_tx = 640,
            .record_rx = 640,
        },
        else => .{
            .server = 3696,
            .core_server = 1840,
            .established = 1216,
            .client = 3520,
            .established_client = 1296,
            .suite = 560,
            .record_tx = 528,
            .record_rx = 528,
        },
    };
    const ceiling: Ceiling = switch (backend.active) {
        .openssl, .@"openssl-approved" => .{
            .server = 2144,
            .core_server = 1792,
            .established = 224,
            .client = 1848,
            .established_client = 304,
            .suite = 520,
            .record_tx = 32,
            .record_rx = 32,
        },
        .@"aws-lc", .@"aws-lc-approved" => .{
            .server = 3872,
            .core_server = 1792,
            .established = 1376,
            .client = 3576,
            .established_client = 1456,
            .suite = 520,
            .record_tx = 608,
            .record_rx = 608,
        },
        .boringssl => .{
            .server = 3840,
            .core_server = 1792,
            .established = 1360,
            .client = 3544,
            .established_client = 1440,
            .suite = 512,
            .record_tx = 600,
            .record_rx = 600,
        },
        .native => native_ceiling,
    };
    comptime {
        assert(@sizeOf(ServerHandshake) <= ceiling.server);
        assert(@sizeOf(handshake_core.Server) <= ceiling.core_server);
        assert(@sizeOf(EstablishedSession) <= ceiling.established);
        assert(@sizeOf(ClientHandshake) <= ceiling.client);
        assert(@sizeOf(EstablishedClientSession) <= ceiling.established_client);
        assert(@sizeOf(Suite) <= ceiling.suite);
        assert(@sizeOf(RecordLayer.Tx) <= ceiling.record_tx);
        assert(@sizeOf(RecordLayer.Rx) <= ceiling.record_rx);
    }
}

// RFC 8446 §4.6.3, §5.1, §6.1 — the extracted session runs the same connected
// code paths as the handshake engine. connectedTestServer is deterministic
// (fixed keypairs, zero random), so one scripted record sequence drives a
// kept-connected control engine and an extracted session in parallel; every
// event — including the KeyUpdate response record bytes, which pin the TX key
// and sequence continuity — must match exactly.
test "extractEstablished: connected events match the handshake engine" {
    var control = try connectedTestServer();
    defer control.deinit();
    var source = try connectedTestServer();
    var expected_export: [32]u8 = undefined;
    try source.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &expected_export);
    var client_tx = try peer_layer.fromServerRx(&source);
    defer client_tx.deinit();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();
    var session_export: [32]u8 = undefined;
    try session.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &session_export);
    try testing.expectEqualSlices(u8, &expected_export, &session_export);

    var wire_buf: [128]u8 = undefined;
    var rx_buf: [128]u8 = undefined;
    var control_out: [128]u8 = undefined;
    var session_out: [128]u8 = undefined;

    // Inbound application data classifies identically.
    const app_wire = try client_tx.encrypt(.application_data, "ping", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const control_ev = try control.handleRecord(rx_buf[0..app_wire.len], &control_out);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const session_ev = try session.handle(rx_buf[0..app_wire.len], &session_out);
    try expectSameEstablishedEvent(control_ev, session_ev);

    // An update_requested KeyUpdate ratchets RX and elicits the same response
    // record under the same old TX key and sequence (§4.6.3).
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const control_ku = try control.handleRecord(rx_buf[0..ku_wire.len], &control_out);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const session_ku = try session.handle(rx_buf[0..ku_wire.len], &session_out);
    try expectSameEstablishedEvent(control_ku, session_ku);
    control.completeWrite();
    session.completeWrite();

    // The ratcheted epochs stay aligned: the peer's next record decrypts on
    // both engines.
    var client_tx_next = try peer_layer.fromServerRx(&control);
    defer client_tx_next.deinit();
    const after_wire = try client_tx_next.encrypt(.application_data, "after", &wire_buf);
    @memcpy(rx_buf[0..after_wire.len], after_wire);
    const control_after = try control.handleRecord(rx_buf[0..after_wire.len], &control_out);
    @memcpy(rx_buf[0..after_wire.len], after_wire);
    const session_after = try session.handle(rx_buf[0..after_wire.len], &session_out);
    try expectSameEstablishedEvent(control_after, session_after);

    // close_notify closes both cleanly (§6.1).
    const close_notify = [_]u8{ 0x01, 0x00 };
    const close_wire = try client_tx_next.encrypt(.alert, &close_notify, &wire_buf);
    @memcpy(rx_buf[0..close_wire.len], close_wire);
    const control_close = try control.handleRecord(rx_buf[0..close_wire.len], &control_out);
    @memcpy(rx_buf[0..close_wire.len], close_wire);
    const session_close = try session.handle(rx_buf[0..close_wire.len], &session_out);
    try expectSameEstablishedEvent(control_close, session_close);
}

// RFC 8446 §4.6.3 — the extracted session owns the traffic record layers and
// their backend contexts; the pooled handshake engine can be deinit'd
// immediately without double-freeing them, and the session stays fully live.
test "extractEstablished: engine is consumed and immediate deinit is safe" {
    var server = try connectedTestServer();
    try testing.expect(server.isConnected());
    var session = server.extractEstablished();
    defer session.deinit();
    try testing.expect(!server.isConnected());
    server.deinit();

    var client_tx = try peer_layer.fromSessionRx(&session);
    defer client_tx.deinit();
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const app_wire = try client_tx.encrypt(.application_data, "live", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "live", ev.application_data);

    var out: [64]u8 = undefined;
    _ = try session.sendApplicationData("ack", &out);
    try testing.expect(session.hasPendingWrite());
    session.completeWrite();
}

// #81/#115 — extraction wipes the record-layer bytes left behind in the
// consumed engine immediately, without freeing the moved contexts: on the
// inline-context backends (AWS-LC, BoringSSL) those bytes are the live
// traffic keys, and on OpenSSL they are the key/IV duplicates plus stale
// context pointers. The session's moved copies stay live. The all-zero
// assertion is deliberately exact so it also fails under Debug
// `= undefined` poison (0xaa) and under fast mode, where `= undefined`
// is a no-op — see the ReleaseFast mutation record in PRODUCTION_READINESS.
test "extractEstablished: moved-from rx/tx are wiped, the session's copies stay live" {
    var server = try connectedTestServer();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&server.rx), 0));
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&server.tx), 0));

    var session = server.extractEstablished();
    defer session.deinit();

    // Assert before deinit: deinit's `self.* = undefined` would overwrite
    // the very bytes under test.
    try testing.expect(mem.allEqual(u8, mem.asBytes(&server.rx), 0));
    try testing.expect(mem.allEqual(u8, mem.asBytes(&server.tx), 0));
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&session.rx), 0));
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&session.tx), 0));
    server.deinit();

    // The moved copies are the live ones: application data still flows
    // through the session after the source was wiped.
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const app_wire = try client_tx.encrypt(.application_data, "live", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "live", ev.application_data);
}

// RFC 8446 §4.6.3 — receive() defers the update_requested response: the
// obligation carries into the session and blocks application writes until the
// caller serializes its own response.
test "extractEstablished: deferred KeyUpdate obligation blocks application writes" {
    var server = try connectedTestServer();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    // The client's update_requested KeyUpdate is received by the handshake
    // engine before extraction, deferring the response (§4.6.3)…
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var wire_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ev = try server.receiveRecord(rx_buf[0..ku_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, ev.key_update);
    try testing.expect(server.hasPendingKeyUpdateResponse());

    // …and the obligation must carry into the extracted session.
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();
    try testing.expect(session.hasPendingKeyUpdateResponse());

    var out: [64]u8 = undefined;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        session.sendApplicationData("blocked", &out),
    );
    _ = try session.sendKeyUpdate(&out, .update_not_requested);
    session.completeWrite();
    try testing.expect(!session.hasPendingKeyUpdateResponse());
    _ = try session.sendApplicationData("resumed", &out);
    session.completeWrite();
}

// RFC 8446 §4.6.3, §5.2 — EstablishedSession.sendPreparedApplicationData
// refuses an owed KeyUpdate response and a pending write, and encrypts
// plaintext already staged in out[header_len..] in place so the peer
// decrypts the exact bytes.
test "extractEstablished: sendPreparedApplicationData encrypts staged plaintext" {
    var server = try connectedTestServer();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();
    var client_tx = try peer_layer.fromSessionRx(&session);
    defer client_tx.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var wire_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ev = try session.receive(rx_buf[0..ku_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, ev.key_update);
    try testing.expect(session.hasPendingKeyUpdateResponse());

    var out: [max_out_len]u8 = undefined;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        session.sendPreparedApplicationData("blocked".len, &out),
    );
    _ = try session.sendKeyUpdate(&out, .update_not_requested);
    session.completeWrite();
    try testing.expect(!session.hasPendingKeyUpdateResponse());

    var peer_tx = try peer_layer.fromSessionTx(&session);
    defer peer_tx.deinit();
    const plaintext = "prepared-plaintext";
    @memcpy(out[frame.header_len..][0..plaintext.len], plaintext);
    const record = try session.sendPreparedApplicationData(plaintext.len, &out);
    try testing.expect(session.hasPendingWrite());
    try testing.expectError(
        error.PendingWrite,
        session.sendPreparedApplicationData(plaintext.len, &out),
    );
    session.completeWrite();

    const decrypted = try peer_tx.decrypt(record);
    try testing.expectEqual(.application_data, decrypted.content_type);
    try testing.expectEqualSlices(u8, plaintext, decrypted.content);
}

// RFC 8446 §4.6.3 — the consecutive-KeyUpdate flood cap carries into the
// extracted session, and non-empty application data resets it.
test "extractEstablished: KeyUpdate flood cap survives extraction and resets on app data" {
    var server = try connectedTestServer();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    var peer_tx = try peer_layer.fromSessionRx(&session);
    defer peer_tx.deinit();
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };

    var i: usize = 0;
    const result = while (i < max_post_handshake_messages + 1) : (i += 1) {
        const ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);
        _ = session.receive(rx_buf[0..ku_wire.len]) catch |e| break e;
        const next = try peer_layer.fromSessionRx(&session);
        peer_tx.deinit();
        peer_tx = next;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);

    // The rejected KeyUpdate did not ratchet RX, so the peer is still on the
    // live epoch. Non-empty application data resets the cap (§4.6.3)…
    const app_wire = try peer_tx.encrypt(.application_data, "reset", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const app_ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "reset", app_ev.application_data);

    // …and the next KeyUpdate is accepted again.
    const ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ku_ev = try session.receive(rx_buf[0..ku_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_not_requested, ku_ev.key_update);
}

// RFC 8446 §5.1 — a KeyUpdate fragmented across records may straddle the
// extraction point: the reassembly fragment carries into the session and the
// completed message ratchets RX exactly as before extraction.
test "extractEstablished: KeyUpdate fragment carries across extraction" {
    var server = try connectedTestServer();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const part1 = try client_tx.encrypt(.handshake, ku[0..2], &wire_buf);
    @memcpy(rx_buf[0..part1.len], part1);
    try testing.expectEqual(ReceiveEvent.none, try server.receiveRecord(rx_buf[0..part1.len]));
    try testing.expectEqual(@as(usize, 2), server.ku_frag.len);

    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    const part2 = try client_tx.encrypt(.handshake, ku[2..5], &wire_buf);
    @memcpy(rx_buf[0..part2.len], part2);
    const ev = try session.receive(rx_buf[0..part2.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, ev.key_update);
    try testing.expect(session.hasPendingKeyUpdateResponse());
}

// RFC 8446 §5.1 — the record-boundary and fragment rules hold after
// extraction: a KeyUpdate must be the last message in its record, and
// application data cannot interleave into a pending KeyUpdate fragment.
test "extractEstablished: KeyUpdate record-boundary and fragment rules hold" {
    var server = try connectedTestServer();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const ku_type = @backingInt(HandshakeType.key_update);
    const ku_requested = @backingInt(KeyUpdateRequest.update_requested);

    // A trailing byte after a complete KeyUpdate in the same record.
    const trailing = [_]u8{ ku_type, 0x00, 0x00, 0x01, ku_requested, 0xff };
    const trailing_wire = try client_tx.encrypt(.handshake, &trailing, &wire_buf);
    @memcpy(rx_buf[0..trailing_wire.len], trailing_wire);
    try testing.expectError(error.UnexpectedMessage, session.receive(rx_buf[0..trailing_wire.len]));

    // A zero-length handshake record.
    const empty_wire = try client_tx.encrypt(.handshake, "", &wire_buf);
    @memcpy(rx_buf[0..empty_wire.len], empty_wire);
    try testing.expectError(error.UnexpectedMessage, session.receive(rx_buf[0..empty_wire.len]));

    // Application data interleaved into a pending fragment.
    const part_wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    @memcpy(rx_buf[0..part_wire.len], part_wire);
    try testing.expectEqual(ReceiveEvent.none, try session.receive(rx_buf[0..part_wire.len]));
    const app_wire = try client_tx.encrypt(.application_data, "mid", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    try testing.expectError(error.UnexpectedMessage, session.receive(rx_buf[0..app_wire.len]));
}

// RFC 8446 §6.1, §6.2 — close_notify closes cleanly and never replaces the
// recorded peer alert; a fatal alert surfaces as PeerAlert with the alert
// retained for diagnostics.
test "extractEstablished: close_notify and fatal alerts keep server semantics" {
    var server = try connectedTestServer();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    try testing.expect(session.lastPeerAlert() == null);
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;

    const fatal = [_]u8{ 0x02, 0x0a }; // fatal, unexpected_message
    const fatal_wire = try client_tx.encrypt(.alert, &fatal, &wire_buf);
    @memcpy(rx_buf[0..fatal_wire.len], fatal_wire);
    try testing.expectError(error.PeerAlert, session.receive(rx_buf[0..fatal_wire.len]));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        session.lastPeerAlert(),
    );

    const close_notify = [_]u8{ 0x01, 0x00 };
    const close_wire = try client_tx.encrypt(.alert, &close_notify, &wire_buf);
    @memcpy(rx_buf[0..close_wire.len], close_wire);
    try testing.expectEqual(ReceiveEvent.closed, try session.receive(rx_buf[0..close_wire.len]));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        session.lastPeerAlert(),
    );
}

// RFC 8446 §4.6.3, §6.1 — the session's own TX paths: alert emission rides the
// pending-write latch, and ratchetTx advances the epoch after an externally
// sent KeyUpdate.
test "extractEstablished: sendAlert latches and ratchetTx advances the TX epoch" {
    var server = try connectedTestServer();
    var client_rx = try peer_layer.fromServerTx(&server);
    defer client_rx.deinit();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    var out: [128]u8 = undefined;
    var rec_buf: [128]u8 = undefined;
    const alert_record = try session.sendAlert(.close_notify, &out);
    try testing.expect(session.hasPendingWrite());
    try testing.expectError(error.PendingWrite, session.sendAlert(.close_notify, &out));
    try testing.expectError(error.PendingWrite, session.ratchetTx(.update_not_requested));
    @memcpy(rec_buf[0..alert_record.len], alert_record);
    const dec = try client_rx.decrypt(rec_buf[0..alert_record.len]);
    try testing.expectEqual(.alert, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x00 }, dec.content);
    session.completeWrite();

    // ratchetTx after an externally sent KeyUpdate: the next record is under
    // the new epoch — undecryptable by the old peer key, decryptable by a
    // fresh clone taken before the send (§4.6.3, §5.3).
    try session.ratchetTx(.update_requested);
    var client_rx_next = try peer_layer.fromSessionTx(&session);
    defer client_rx_next.deinit();
    const app_record = try session.sendApplicationData("next epoch", &out);
    session.completeWrite();
    @memcpy(rec_buf[0..app_record.len], app_record);
    try testing.expectError(
        error.AuthenticationFailed,
        client_rx.decrypt(rec_buf[0..app_record.len]),
    );
    @memcpy(rec_buf[0..app_record.len], app_record);
    const dec_next = try client_rx_next.decrypt(rec_buf[0..app_record.len]);
    try testing.expectEqualSlices(u8, "next epoch", dec_next.content);
}

// RFC 8446 §4.6.3, §7.2 — the SHA-384 arm ratchets through the extracted
// session exactly like the SHA-256 default.
test "extractEstablished: SHA-384 suite ratchets and exchanges app data" {
    var server = try connectedTestServerSha384();
    try testing.expect(server.core.suite == .sha384);
    var expected_export: [32]u8 = undefined;
    try server.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &expected_export);
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();
    try testing.expectEqual(CipherSuite.aes_256_gcm_sha384, session.suite.suite());
    var session_export: [32]u8 = undefined;
    try session.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &session_export);
    try testing.expectEqualSlices(u8, &expected_export, &session_export);

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ku_ev = try session.receive(rx_buf[0..ku_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, ku_ev.key_update);
    try testing.expect(session.hasPendingKeyUpdateResponse());

    // The ratcheted SHA-384 RX epoch accepts the peer's next record.
    var client_tx_next = try peer_layer.fromSessionRx(&session);
    defer client_tx_next.deinit();
    const app_wire = try client_tx_next.encrypt(.application_data, "sha384", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const app_ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "sha384", app_ev.application_data);

    var out: [64]u8 = undefined;
    _ = try session.sendKeyUpdate(&out, .update_not_requested);
    session.completeWrite();
    try testing.expect(!session.hasPendingKeyUpdateResponse());
}

// RFC 8446 §4.6.1 — ticket issuance happens before extraction: the handshake
// engine prepares and sends the ticket, the client accepts it, and the
// extracted session keeps serving application data on the same connection.
test "extractEstablished: NewSessionTicket is issued before extraction" {
    var pair = try connectedTestPair();
    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    var server_out: [512]u8 = undefined;
    const record = try pair.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "opaque-ticket",
        },
        &server_out,
    );
    pair.server.completeWrite();
    var client_out: [128]u8 = undefined;
    const event = try pair.client.handleRecord(server_out[0..record.len], &client_out);
    switch (event) {
        .new_session_ticket => {},
        else => return error.UnexpectedEvent,
    }

    var session = pair.server.extractEstablished();
    defer session.deinit();
    pair.server.deinit();
    defer pair.client.deinit();

    var wire_buf: [64]u8 = undefined;
    const app_wire = try pair.client.sendApplicationData("after ticket", &wire_buf);
    pair.client.completeWrite();
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "after ticket", ev.application_data);
}

// RFC 8446 §4.6.3 — simultaneous KeyUpdate messages are legal; each side
// ratchets independent send/receive traffic keys and remains connected.
test "key update: simultaneous update_requested remains connected" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();
    try testing.expect(pair.client.isConnected());
    try testing.expect(pair.server.isConnected());

    var client_update_buf: [64]u8 = undefined;
    const client_update = try pair.client.sendKeyUpdate(&client_update_buf, .update_requested);
    var client_update_wire: [64]u8 = undefined;
    @memcpy(client_update_wire[0..client_update.len], client_update);
    pair.client.completeWrite();

    var server_update_buf: [64]u8 = undefined;
    const server_update = try pair.server.sendKeyUpdate(&server_update_buf, .update_requested);
    var server_update_wire: [64]u8 = undefined;
    @memcpy(server_update_wire[0..server_update.len], server_update);
    pair.server.completeWrite();

    var server_out: [64]u8 = undefined;
    const server_event = try pair.server.handleRecord(
        client_update_wire[0..client_update.len],
        &server_out,
    );
    const server_response = switch (server_event) {
        .key_update => |ku| ku.response.?,
        else => return error.UnexpectedEvent,
    };
    var server_response_wire: [64]u8 = undefined;
    @memcpy(server_response_wire[0..server_response.len], server_response);
    pair.server.completeWrite();

    var client_out: [64]u8 = undefined;
    const client_event = try pair.client.handleRecord(
        server_update_wire[0..server_update.len],
        &client_out,
    );
    const client_response = switch (client_event) {
        .key_update => |ku| ku.response.?,
        else => return error.UnexpectedEvent,
    };
    var client_response_wire: [64]u8 = undefined;
    @memcpy(client_response_wire[0..client_response.len], client_response);
    pair.client.completeWrite();

    // The peer's response KeyUpdate(update_not_requested) surfaces as
    // key_update with rx=true, tx=false, response=null.
    const client_final = try pair.client.handleRecord(
        server_response_wire[0..server_response.len],
        &client_out,
    );
    try testing.expect(client_final == .key_update);
    try testing.expectEqual(true, client_final.key_update.rx);
    try testing.expectEqual(false, client_final.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), client_final.key_update.response);

    const server_final = try pair.server.handleRecord(
        client_response_wire[0..client_response.len],
        &server_out,
    );
    try testing.expect(server_final == .key_update);
    try testing.expectEqual(true, server_final.key_update.rx);
    try testing.expectEqual(false, server_final.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), server_final.key_update.response);

    var client_app_buf: [64]u8 = undefined;
    const client_app = try pair.client.sendApplicationData("client pong", &client_app_buf);
    var client_app_wire: [64]u8 = undefined;
    @memcpy(client_app_wire[0..client_app.len], client_app);
    pair.client.completeWrite();
    try testing.expectEqualStrings(
        "client pong",
        try pair.server.receiveApplicationData(client_app_wire[0..client_app.len]),
    );

    var server_app_buf: [64]u8 = undefined;
    const server_app = try pair.server.sendApplicationData("server pong", &server_app_buf);
    var server_app_wire: [64]u8 = undefined;
    @memcpy(server_app_wire[0..server_app.len], server_app);
    pair.server.completeWrite();
    const app_event = try pair.client.handleRecord(server_app_wire[0..server_app.len], &client_out);
    try testing.expectEqualStrings("server pong", app_event.application_data);
}

// RFC 8446 Appendix A — server state machine must reject arbitrary inbound
// records without panics.
fn fuzzHandleRecord(_: void, input: []const u8) anyerror!void {
    const key_seed: [32]u8 = @splat(0x42);
    const keypair = x25519.KeyPair.generateDeterministic(.init(key_seed)) catch unreachable;
    var server: ServerHandshake = .init(.{}, try testConfig(keypair));
    defer server.deinit();

    var record_buf: [max_out_len + 64]u8 = undefined;
    const n = @min(input.len, record_buf.len);
    @memcpy(record_buf[0..n], input[0..n]);
    var out: [4096]u8 = undefined;
    _ = server.handleRecord(record_buf[0..n], &out) catch return;
}

// RFC 8446 Appendix A — malformed server inputs are covered by fuzzing.
test "fuzz: ServerHandshake.handleRecord rejects arbitrary input" {
    try fuzz_compat.fuzzBytes(fuzzHandleRecord, {}, .{});
}

// RFC 8446 Appendix A — connected-state encrypted dispatch must reject
// arbitrary post-auth records without panics.
fn fuzzConnectedHandleRecord(_: void, input: []const u8) anyerror!void {
    var server = try connectedTestServer();
    defer server.deinit();

    var record_buf: [max_out_len + 64]u8 = undefined;
    const n = @min(input.len, record_buf.len);
    @memcpy(record_buf[0..n], input[0..n]);
    var out: [4096]u8 = undefined;
    _ = server.handleRecord(record_buf[0..n], &out) catch return;
}

test "fuzz: connected ServerHandshake.handleRecord rejects arbitrary input" {
    var server = try connectedTestServer();
    defer server.deinit();

    var app_tx = try peer_layer.fromServerRx(&server);
    defer app_tx.deinit();
    var app_buf: [64]u8 = undefined;
    const app = try app_tx.encrypt(.application_data, "fuzz", &app_buf);

    var ku_tx = try peer_layer.fromServerRx(&server);
    defer ku_tx.deinit();
    var ku_buf: [64]u8 = undefined;
    const ku_msg = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const ku = try ku_tx.encrypt(.handshake, &ku_msg, &ku_buf);

    const corpus: []const []const u8 = &.{
        app,
        ku,
        &.{},
        &.{ 23, 0x03, 0x03, 0x00, 0x04 },
    };
    try fuzz_compat.fuzzBytes(fuzzConnectedHandleRecord, {}, .{ .corpus = corpus });
}

test "application data: server sends and receives" {
    var server = try connectedTestServer();
    defer server.deinit();
    try testing.expect(server.isConnected());

    var server_wire: [128]u8 = undefined;
    var server_rx = try peer_layer.fromServerTx(&server);
    defer server_rx.deinit();
    const sent = try server.sendApplicationData("hello", &server_wire);
    const dec_sent = try server_rx.decrypt(server_wire[0..sent.len]);
    try testing.expectEqual(.application_data, dec_sent.content_type);
    try testing.expectEqualStrings("hello", dec_sent.content);

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var client_wire: [128]u8 = undefined;
    const incoming = try client_tx.encrypt(.application_data, "world", &client_wire);
    try testing.expectEqualStrings(
        "world",
        try server.receiveApplicationData(client_wire[0..incoming.len]),
    );
}

fn expectInMemoryAuthenticatedHandshake(suite: CipherSuite) !void {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.alpn = &.{"h2"};
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [2048]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    server.core.alpn = &.{"h2"};
    const suites = [_]CipherSuite{suite};
    server.supported_suites = &suites;
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(suite, server.core.selectedSuite().?);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer_api,
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expect(server.isConnected());
    try testing.expectEqualStrings("h2", client.selectedAlpnProtocol().?);
    try testing.expectEqualStrings("h2", server.selectedAlpnProtocol().?);

    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );

    const server_app = try server.sendApplicationData("pong", &server_out);
    var server_app_mut: [128]u8 = undefined;
    @memcpy(server_app_mut[0..server_app.len], server_app);
    const ev = try client.handleRecord(server_app_mut[0..server_app.len], &client_out);
    try testing.expectEqualStrings("pong", ev.application_data);
}

// RFC 8446 §4.6.3, §7.2 — full KeyUpdate round trip over an in-memory
// connection. The server initiates KeyUpdate(update_requested); the client
// responds with KeyUpdate(update_not_requested); both sides ratchet both
// traffic keys; application data flows under the new keys.
fn expectInMemoryKeyUpdateRoundTrip(suite: CipherSuite) !void {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    const suites = [_]CipherSuite{suite};
    server.supported_suites = &suites;
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());

    try expectKeyUpdateExchange(&client, &server);
}

fn expectKeyUpdateExchange(
    client: *ClientHandshake,
    server: *ServerHandshake,
) !void {
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    // Server initiates KeyUpdate(update_requested) — encrypted under the
    // current server TX key, then server TX ratchets.
    const ku_record = try server.sendKeyUpdate(&server_out, .update_requested);
    server.completeWrite();

    // Client receives the KeyUpdate, ratchets RX, responds with its own
    // KeyUpdate(update_not_requested) under the old client TX key, then
    // client TX ratchets.
    var ku_mut: [128]u8 = undefined;
    @memcpy(ku_mut[0..ku_record.len], ku_record);
    const ku_ev = try client.handleRecord(ku_mut[0..ku_record.len], &client_out);
    try testing.expect(ku_ev == .key_update);
    try testing.expectEqual(true, ku_ev.key_update.rx);
    try testing.expectEqual(true, ku_ev.key_update.tx);
    const ku_resp = ku_ev.key_update.response.?;
    client.completeWrite();

    // Server receives the client's KeyUpdate response — ratchets RX.
    var ku_resp_mut: [128]u8 = undefined;
    @memcpy(ku_resp_mut[0..ku_resp.len], ku_resp);
    const ku_resp_ev = try server.handleRecord(ku_resp_mut[0..ku_resp.len], &server_out);
    try testing.expect(ku_resp_ev == .key_update);
    try testing.expectEqual(true, ku_resp_ev.key_update.rx);
    try testing.expectEqual(false, ku_resp_ev.key_update.tx);

    // Application data under the new keys: client → server.
    const app1 = try client.sendApplicationData("after-ku", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "after-ku",
        try server.receiveApplicationData(client_out[0..app1.len]),
    );

    // Application data under the new keys: server → client.
    const app2 = try server.sendApplicationData("pong-ku", &server_out);
    var app2_mut: [128]u8 = undefined;
    @memcpy(app2_mut[0..app2.len], app2);
    const app2_ev = try client.handleRecord(app2_mut[0..app2.len], &client_out);
    try testing.expectEqualStrings("pong-ku", app2_ev.application_data);
}
test "in-memory authenticated client-server handshake reaches app data" {
    try expectInMemoryAuthenticatedHandshake(.aes_128_gcm_sha256);
}

// RFC 8446 §9.1 — all mandatory TLS 1.3 cipher suites complete the full handshake.
test "in-memory authenticated client-server handshake suite matrix" {
    for (root.capabilities.cipher_suites) |suite| {
        try expectInMemoryAuthenticatedHandshake(suite);
    }
}

// RFC 8446 §4.6.3, §7.2 — server-initiated KeyUpdate(update_requested) over a
// real in-memory connection: the client must respond with its own
// KeyUpdate(update_not_requested), both sides ratchet TX and RX keys, and
// application data flows under the new keys. Tested across all three
// mandatory cipher suites — the ChaCha20-Poly1305 case is specifically
// included because TLS-Anvil's respondsWithValidKeyUpdate found a
// BoringSSL-specific failure under ChaCha20 that the AES-only unit tests
// missed (#71).
test "in-memory KeyUpdate round trip across all cipher suites" {
    for (root.capabilities.cipher_suites) |suite| {
        try expectInMemoryKeyUpdateRoundTrip(suite);
    }
}

const ExternalPskTestLookup = struct {
    identity: []const u8,
    psk: []const u8,
    cipher_suite: CipherSuite,

    fn get(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
        const self: *ExternalPskTestLookup = @ptrCast(@alignCast(context));
        if (!mem.eql(u8, query.identity, self.identity)) return false;
        out.* = .init(self.psk, self.cipher_suite);
        out.kind = .external;
        return true;
    }

    fn pskLookup(self: *ExternalPskTestLookup) PskLookup {
        return .{ .context = self, .lookup = get };
    }
};

fn expectExternalPskFlight(rx: *RecordLayer, record: []const u8) !void {
    var wire: [4096]u8 = undefined;
    @memcpy(wire[0..record.len], record);
    const decrypted = try rx.decrypt(wire[0..record.len]);
    try testing.expectEqual(.handshake, decrypted.content_type);
    var reader: HandshakeReader = .init(decrypted.content);
    try testing.expectEqual(.encrypted_extensions, (try reader.next()).?.type);
    try testing.expectEqual(.finished, (try reader.next()).?.type);
    try testing.expect((try reader.next()) == null);
}

// RFC 8446 §2.2, §4.2.11.1 — an external PSK authenticates both peers without
// a server certificate, and psk_dhe_ke still permits application data. A
// PSK-only handshake needs no leaf public key storage.
test "external PSK handshake needs no server credentials" {
    const identity = "nvme0n1";
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = null,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var certificate_storage: [1024]u8 = undefined;
    client.bindStorage(.{ .peer_certificate = &certificate_storage });
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .external = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(try .generate()), .random = .zero },
    );
    defer server.deinit();
    try testing.expect(server.server_credentials == .none);
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    server.completeWrite();
    try testing.expect(server.core.selectedPsk() != null);
    try client.processServerHello(sh_record[frame.header_len..]);

    var flight_rx = try peer_layer.fromServerTx(&server);
    defer flight_rx.deinit();
    const flight = (try server.sendServerFlight(&server_out)).?;
    try expectExternalPskFlight(&flight_rx, flight);
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expectEqual(@as(usize, 0), client.peerCertificateChain().len);

    const ping = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings("ping", try server.receiveApplicationData(
        client_out[0..ping.len],
    ));
    const pong = try server.sendApplicationData("pong", &server_out);
    server.completeWrite();
    var pong_wire: [128]u8 = undefined;
    @memcpy(pong_wire[0..pong.len], pong);
    const pong_event = try client.handleRecord(pong_wire[0..pong.len], &client_out);
    try testing.expectEqualStrings("pong", pong_event.application_data);
}

// RFC 8446 §4.2.11.2 — a PSK is bound to one hash, and the server skips an
// entry that no offered suite can use. A default server prefers AES-128, so a
// SHA-384 PSK completes only on a server configured for
// TLS_AES_256_GCM_SHA384. This is the case the guide documents.
test "external PSK with a SHA-384 key completes on a SHA-384 server" {
    const identity = "nvme0n2";
    const psk: [48]u8 = @splat(0x5a);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var certificate_storage: [1024]u8 = undefined;
    client.bindStorage(.{ .peer_certificate = &certificate_storage });
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .external = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_256_gcm_sha384,
    } });
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_256_gcm_sha384,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(try .generate()), .random = .zero },
    );
    defer server.deinit();
    server.supported_suites = &.{.aes_256_gcm_sha384};
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    server.completeWrite();
    try testing.expect(server.core.selectedPsk() != null);
    try client.processServerHello(sh_record[frame.header_len..]);

    var flight_rx = try peer_layer.fromServerTx(&server);
    defer flight_rx.deinit();
    const flight = (try server.sendServerFlight(&server_out)).?;
    try expectExternalPskFlight(&flight_rx, flight);
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expectEqual(@as(usize, 0), client.peerCertificateChain().len);

    const ping = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings("ping", try server.receiveApplicationData(
        client_out[0..ping.len],
    ));
    const pong = try server.sendApplicationData("pong", &server_out);
    server.completeWrite();
    var pong_wire: [128]u8 = undefined;
    @memcpy(pong_wire[0..pong.len], pong);
    const pong_event = try client.handleRecord(pong_wire[0..pong.len], &client_out);
    try testing.expectEqualStrings("pong", pong_event.application_data);
}

// RFC 8446 §4.2.11 — an unknown external identity declines PSK authentication
// and falls through to the certificate flight.
test "external PSK decline falls through to certificates" {
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var certificate_storage: [1024]u8 = undefined;
    client.bindStorage(.{ .peer_certificate = &certificate_storage });
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .external = .{
        .identity = "unknown",
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = "different",
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(try .generate()), .random = .zero },
    );
    defer server.deinit();
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    try setScenarioCredentials(&server, &.{serverEcdsaCertDer()}, signer.signer());
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    server.completeWrite();
    try testing.expect(server.core.selectedPsk() == null);
    try client.processServerHello(sh_record[frame.header_len..]);

    const flight = (try server.sendServerFlight(&server_out)).?;
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expectEqual(@as(usize, 1), client.peerCertificateChain().len);
    try testing.expectEqualSlices(u8, serverEcdsaCertDer(), client.peerLeafDer().?);
}

// RFC 8446 §4.2.11.2, §6.2 — a bad binder for a known external identity is a
// cryptographic failure and receives decrypt_error, not certificate fallback.
test "external PSK binder tamper aborts with decrypt_error" {
    const identity = "nvme0n1";
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .external = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    client_out[ch_record.len - 1] ^= 1;

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(try .generate()), .random = .zero },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    try testing.expectError(
        error.InvalidPskBinder,
        server.acceptClientHello(ch_record, &server_out),
    );
    const description = alert.alertForError(error.InvalidPskBinder).?;
    try testing.expectEqual(.decrypt_error, description);
    const alert_record = try server.sendAlert(description, &server_out);
    const header = try frame.parseHeader(alert_record);
    try testing.expectEqual(.alert, header.content_type);
    const received = try alert.parse(alert_record[frame.header_len..]);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.decrypt_error, received.description);
}

const ExternalHrrBinderCase = enum { valid, tampered };

fn expectExternalPskHrr(case: ExternalHrrBinderCase) !void {
    const group: NamedGroup = .secp256r1_mlkem768;
    if (!capabilities.supportsHybridGroup(.server, group)) return error.SkipZigTest;
    const identity = "nvme0n1";
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &.{group}, .initial_key_share = null },
    });
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch1_record = try client.startWithPsk(&client_out, .{ .external = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup(), .hybrid_groups = &.{group} },
        .{ .keypairs = try .init(try .generate()), .random = .zero },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const hrr_record = try server.acceptClientHello(ch1_record, &server_out);
    try testing.expect(server.core.selectedPsk() == null);
    var hrr_wire: [4096]u8 = undefined;
    @memcpy(hrr_wire[0..hrr_record.len], hrr_record);
    const hrr_event = try client.handleRecord(hrr_wire[0..hrr_record.len], &client_out);
    const ch2_record = switch (hrr_event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    if (case == .tampered) client_out[ch2_record.len - 1] ^= 1;

    const sh_record = server.acceptClientHello(ch2_record, &server_out) catch |err| {
        try testing.expectEqual(.tampered, case);
        try testing.expectEqual(error.InvalidPskBinder, err);
        return;
    };
    try testing.expectEqual(.valid, case);
    try testing.expect(server.core.selectedPsk() != null);
    server.completeWrite();
    try client.processServerHello(sh_record[frame.header_len..]);

    var flight_rx = try peer_layer.fromServerTx(&server);
    defer flight_rx.deinit();
    const flight = (try server.sendServerFlight(&server_out)).?;
    try expectExternalPskFlight(&flight_rx, flight);
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
}

// RFC 8446 §4.1.2, §4.2.11.2, §7.1 — ClientHello2 retains the external PSK
// kind and recomputes its binder over the retry transcript.
test "external PSK survives HelloRetryRequest" {
    try expectExternalPskHrr(.valid);
}

// RFC 8446 §4.2.11.2, §6.2 — a bad external binder in ClientHello2 aborts.
test "external PSK binder tamper in ClientHello2 aborts" {
    try expectExternalPskHrr(.tampered);
}

// RFC 8446 §4.2.11 — selectPsk parses a PSK ClientHello, looks up the PSK,
// and verifies the binder over the truncated prefix.
test "selectPsk: verifies the binder for a matching PSK identity" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var out: [2048]u8 = undefined;
    const record = try client.startWithPsk(&out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    const ch_msg = record[frame.header_len..];
    const parsed = try client_hello.parse(ch_msg, .{});

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, entry: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            entry.* = .init(self.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };
    const lookup: PskLookup = .{ .context = &lookup_ctx, .lookup = Lookup.l };

    const sel = try selectPsk(parsed, ch_msg, lookup, .aes_128_gcm_sha256);
    try testing.expect(sel != null);
    try testing.expectEqual(@as(usize, 0), sel.?.identity_index);
}

test "selectPsk: rejects a PSK binder that does not verify" {
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    const wrong_psk = @as([32]u8, @splat(0x42));

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&wrong_psk);
    var out: [2048]u8 = undefined;
    const record = try client.startWithPsk(&out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    const ch_msg = record[frame.header_len..];
    const parsed = try client_hello.parse(ch_msg, .{});

    const right_psk = blk: {
        const rm: hkdf.HkdfSha256.Prk = .init(.{
            0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
            0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
            0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
            0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
        });
        break :blk hkdf.HkdfSha256.resumptionPsk(rm, &.{ 0x00, 0x00 });
    };
    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, entry: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            entry.* = .init(self.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &right_psk.data, .identity = &identity };
    const lookup: PskLookup = .{ .context = &lookup_ctx, .lookup = Lookup.l };

    try testing.expectError(
        error.InvalidPskBinder,
        selectPsk(parsed, ch_msg, lookup, .aes_128_gcm_sha256),
    );
}

// RFC 8446 §4.2.11 — the server selects the first known hash-compatible
// identity. A bad binder aborts instead of trying a later valid identity.
test "selectPsk: a bad first binder aborts before a later valid identity" {
    const offers = [_]TestPskOffer{ .{ .identity = "a" }, .{ .identity = "b" } };
    const psks = [_][32]u8{ @splat(0xa5), @splat(0x5a) };
    var base: [1024]u8 = undefined;
    const base_ch = try encodeClientHelloWithPskForTest(
        &base,
        (try x25519.KeyPair.generate()).public_key,
        null,
        &.{},
        .psk_dhe_ke,
        "a",
        0,
        Sha256.digest_length,
        false,
    );
    var msg: [1024]u8 = undefined;
    const multi = try clientHelloWithPskIdentities(&msg, base_ch.msg, &offers, 0);
    for (&psks, 0..) |*psk, index| {
        const H = hkdf.HkdfSha256;
        const early = H.pskEarlySecret(psk);
        const binder_key = H.resumptionBinderKey(early);
        const fin_key = H.finishedKey(.{ .data = binder_key.data });
        var th: H.TranscriptHash = undefined;
        Sha256.hash(multi.msg[0..multi.binder_list_offset], &th.data, .{});
        const binder = H.binder(fin_key, &th);
        const offset = multiPskBinderOffset(multi, &offers, index);
        @memcpy(msg[offset..][0..binder.len], &binder);
    }
    msg[multiPskBinderOffset(multi, &offers, 0)] ^= 1;

    const entries = [_]RetryPskLookupEntry{
        .{ .identity = "a", .psk = &psks[0], .cipher_suite = .aes_128_gcm_sha256 },
        .{ .identity = "b", .psk = &psks[1], .cipher_suite = .aes_128_gcm_sha256 },
    };
    var table: RetryPskTable = .{ .entries = &entries };
    const lookup: PskLookup = .{ .context = &table, .lookup = RetryPskTable.lookup };
    const parsed = try client_hello.parse(multi.msg, .{});
    try testing.expectError(
        error.InvalidPskBinder,
        selectPsk(parsed, multi.msg, lookup, .aes_128_gcm_sha256),
    );
}

// RFC 8446 §4.2.11 — the binders list-length field is attacker-controlled.
// A binders_len near u16 max must not overflow the bounds-check arithmetic
// in selectPsk. Regression for the #72 class bug found by the H5 hunt: line
// 369 evaluated `2 + identities_len + 2 + binders_len` in u16 before widening.
test "selectPsk: oversized binders_len does not overflow" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var out: [2048]u8 = undefined;
    const record = try client.startWithPsk(&out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    // Work on a mutable copy of the ClientHello body (skip the record header).
    var ch_msg: [2048]u8 = undefined;
    @memcpy(ch_msg[0 .. record.len - frame.header_len], record[frame.header_len..]);
    const ch_body = ch_msg[0 .. record.len - frame.header_len];
    const parsed = try client_hello.parse(ch_body, .{});

    // Overwrite the binders_len field (2 bytes at binders_offset) with 0xFFFF.
    ch_body[parsed.binders_offset] = 0xff;
    ch_body[parsed.binders_offset + 1] = 0xff;

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, entry: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            entry.* = .init(self.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };
    const lookup: PskLookup = .{ .context = &lookup_ctx, .lookup = Lookup.l };

    // Must return an error, not panic.
    _ = selectPsk(parsed, ch_body, lookup, .aes_128_gcm_sha256) catch return;
    return error.TestExpectedError;
}

// RFC 8446 §4.2.9 — a ClientHello with pre_shared_key but without
// psk_key_exchange_modes is invalid, and the server MUST abort.
test "PSK offer without psk_key_exchange_modes aborts" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [2048]u8 = undefined;
    const record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    const mode_extension = mem.find(
        u8,
        record,
        &.{ 0x00, 0x2d, 0x00, 0x02, 0x01, 0x01 },
    ) orelse return error.TestUnexpectedResult;
    client_out[mode_extension + 1] = 0x15; // padding extension

    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [2048]u8 = undefined;
    try testing.expectError(
        error.MissingExtension,
        server.acceptClientHello(record, &server_out),
    );
}

// RFC 8446 §4.2.9, §4.6.1 — tls implements psk_dhe_ke only. A valid PSK
// offer with only psk_ke falls back to a full handshake and cannot receive a
// ticket for a mode it did not advertise.
test "PSK offer with only psk_ke disables resumption and ticket issuance" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [2048]u8 = undefined;
    const record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    const mode_extension = mem.find(
        u8,
        record,
        &.{ 0x00, 0x2d, 0x00, 0x02, 0x01, 0x01 },
    ) orelse return error.TestUnexpectedResult;
    client_out[mode_extension + 5] = @backingInt(client_hello.PskKeyExchangeMode.psk_ke);
    const ch_msg = record[frame.header_len..];
    const parsed = try client_hello.parse(ch_msg, .{});
    const early = hkdf.HkdfSha256.pskEarlySecret(&psk);
    const binder_key = hkdf.HkdfSha256.resumptionBinderKey(early);
    const fin_key = hkdf.HkdfSha256.finishedKey(.{ .data = binder_key.data });
    var th: hkdf.HkdfSha256.TranscriptHash = undefined;
    Sha256.hash(ch_msg[0..parsed.binders_offset], &th.data, .{});
    const binder = hkdf.HkdfSha256.binder(fin_key, &th);
    @memcpy(client_out[frame.header_len + parsed.binders_offset + 3 ..][0..binder.len], &binder);

    const Lookup = struct {
        const Context = struct {
            psk: []const u8,
            identity: []const u8,
        };
        fn lookup(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, query.identity, ctx.identity)) return false;
            out.* = .init(ctx.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_context: Lookup.Context = .{ .psk = &psk, .identity = &identity };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(record, &server_out);
    try testing.expect(server.core.selectedPsk() == null);

    // Isolate the post-handshake issuance guard from the rest of the full
    // handshake: removing the compatibility check must make this assertion red.
    server.core.phase = .{ .connected = .{
        .selected_psk = null,
        .selected_alpn = "",
        .ticket_compatibility = .unavailable,
        .client_certificate = &.{},
        .early_data_end = .pending,
        .group = .x25519,
    } };
    switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| {
            s.epoch = .{ .application = .{
                .resumption_master = .init(@splat(0x42)),
                .resumption_master_valid = true,
            } };
        },
        else => unreachable,
    }
    try testing.expectError(error.IncompatiblePskModes, server.deriveTicketPsk());
}

// RFC 8446 §4.4.2 — selecting a PSK does not implicitly preserve a client
// certificate identity. A server requiring fresh client authentication declines
// the PSK and completes the full certificate-authenticated handshake.
test "client authentication policy declines PSK resumption" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "client-auth-ticket";
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.core.credentials = try .init(.init(&.{clientEcdsaCertDer()}), client_signer.signer());
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.server_name.appendSliceAssumeCapacity("ztls.server.test");

    var client_out: [4096]u8 = undefined;
    const record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    client.completeWrite();

    const Lookup = struct {
        const Context = struct {
            identity: []const u8,
            psk: []const u8,
        };
        fn lookup(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, query.identity, ctx.identity)) return false;
            out.* = .init(ctx.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_context: Lookup.Context = .{ .identity = identity, .psk = &psk };
    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const server_hello_record = try server.acceptClientHello(record, &server_out);
    try testing.expect(server.core.selectedPsk() == null);
    try client.processServerHello(server_hello_record[frame.header_len..]);

    var server_signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer server_signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        server_signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |write| write,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expect(server.isConnected());
    try testing.expect(!server.isResumed());
    try testing.expect(server.clientCertificate() != null);
}

fn expectIncompatiblePskNotSelected(
    ticket_suite: CipherSuite,
    negotiated_suite: CipherSuite,
) !void {
    const psk: [48]u8 = @splat(0x42);
    const psk_len: usize = switch (ticket_suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => 32,
        .aes_256_gcm_sha384 => 48,
    };
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, ticket_suite, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(psk[0..psk_len]);
    var client_out: [2048]u8 = undefined;
    const record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });

    const Lookup = struct {
        const Context = struct {
            psk: []const u8,
            identity: []const u8,
            suite: CipherSuite,
        };
        fn lookup(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, query.identity, ctx.identity)) return false;
            out.* = .init(ctx.psk, ctx.suite);
            return true;
        }
    };
    var lookup_context: Lookup.Context = .{
        .psk = psk[0..psk_len],
        .identity = &identity,
        .suite = ticket_suite,
    };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supported_suites = &.{negotiated_suite};
    var server_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(record, &server_out);
    try testing.expect(server.core.selectedPsk() == null);
}

// RFC 8446 §4.2.11.2 — the selected PSK and negotiated cipher suite MUST use
// the same hash. Incompatible SHA-256/SHA-384 combinations are not selected.
test "PSK selection skips cipher suites with an incompatible hash" {
    try expectIncompatiblePskNotSelected(.aes_256_gcm_sha384, .aes_128_gcm_sha256);
    try expectIncompatiblePskNotSelected(.aes_128_gcm_sha256, .aes_256_gcm_sha384);
}

// RFC 8446 §4.2.11, §7.1 — in-memory PSK resumption (psk_dhe_ke): the client
// offers a PSK, the server verifies the binder and selects it, and the
// handshake completes to connected with matching keys and application data.
test "in-memory PSK resumption reaches app data" {
    try expectInMemoryPskResumption(null, .direct, .aes_128_gcm_sha256);
}

// RFC 8446 §4.2.11, §7.1 and RFC 10024 §4 — PSK authentication composes with
// every standardized hybrid shared secret under psk_dhe_ke.
test "in-memory RFC 10024 PSK resumption matrix reaches app data" {
    const groups = [_]NamedGroup{
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
    };
    var tested = false;
    for (groups) |group| {
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;
        try expectInMemoryPskResumption(group, .direct, .aes_128_gcm_sha256);
    }
    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.1.2, §4.2.11.2 and RFC 10024 §4 — ClientHello2 preserves the
// PSK offer and recomputes its binder over the retry transcript while each
// standardized hybrid group supplies the fresh psk_dhe_ke shared secret.
test "in-memory RFC 10024 PSK resumption survives HRR" {
    const groups = [_]NamedGroup{
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
    };
    var tested = false;
    for (groups) |group| {
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;
        try expectInMemoryPskResumption(
            group,
            .hello_retry_request,
            .aes_128_gcm_sha256,
        );
    }
    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.1.2 and §4.2.11.2 — the retry binder uses the selected cipher
// suite's transcript hash. Exercise the compatible 48-byte SHA-384 path.
test "in-memory RFC 10024 SHA-384 PSK resumption survives HRR" {
    const groups = [_]NamedGroup{
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
    };
    var tested = false;
    for (groups) |group| {
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;
        try expectInMemoryPskResumption(
            group,
            .hello_retry_request,
            .aes_256_gcm_sha384,
        );
    }
    if (!tested) return error.SkipZigTest;
}

const PskHandshakePath = enum {
    direct,
    hello_retry_request,
};

fn firstObfuscatedTicketAge(parsed: client_hello.Parsed) !u32 {
    var reader: wiremod.Reader = .init(parsed.psk_ext.?);
    _ = try reader.read(u16);
    const identity_len = try reader.read(u16);
    _ = try reader.readSlice(@as(usize, identity_len));
    return reader.read(u32);
}

const PskLookupContext = struct {
    psk: []const u8,
    identity: []const u8,
    cipher_suite: CipherSuite,

    fn lookup(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
        const self: *PskLookupContext = @ptrCast(@alignCast(context));
        if (!mem.eql(u8, query.identity, self.identity)) return false;
        out.* = .init(self.psk, self.cipher_suite);
        return true;
    }
};

fn derivePskForTest(cipher_suite: CipherSuite, storage: *[48]u8) []const u8 {
    switch (cipher_suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
            const master: hkdf.HkdfSha256.Prk = .init(@splat(0x7d));
            const derived = hkdf.HkdfSha256.resumptionPsk(master, &.{ 0x00, 0x00 });
            @memcpy(storage[0..hkdf.HkdfSha256.prk_len], &derived.data);
            return storage[0..hkdf.HkdfSha256.prk_len];
        },
        .aes_256_gcm_sha384 => {
            const master: hkdf.HkdfSha384.Prk = .init(@splat(0x7d));
            const derived = hkdf.HkdfSha384.resumptionPsk(master, &.{ 0x00, 0x00 });
            @memcpy(storage[0..hkdf.HkdfSha384.prk_len], &derived.data);
            return storage[0..hkdf.HkdfSha384.prk_len];
        },
    }
}

fn pskClientConfig(
    hybrid_group: ?NamedGroup,
    hybrid_groups: []const NamedGroup,
    path: PskHandshakePath,
) !ClientHandshake.Config {
    var keypairs: KeyPairs = try .init(try .generate());
    if (hybrid_group == .secp384r1_mlkem1024) keypairs.useP384(try .generate());
    var config: ClientHandshake.Config = .{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    };
    config.hybrid = .{
        .supported_groups = hybrid_groups,
        .initial_key_share = switch (path) {
            .direct => hybrid_group,
            .hello_retry_request => null,
        },
    };
    return config;
}

fn expectInMemoryPskResumption(
    hybrid_group: ?NamedGroup,
    path: PskHandshakePath,
    cipher_suite: CipherSuite,
) !void {
    var psk_storage: [48]u8 = undefined;
    const psk = derivePskForTest(cipher_suite, &psk_storage);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var group_storage: [1]NamedGroup = undefined;
    const hybrid_groups: []const NamedGroup = if (hybrid_group) |group| blk: {
        group_storage[0] = group;
        break :blk &group_storage;
    } else &.{};
    const client_config = try pskClientConfig(hybrid_group, hybrid_groups, path);
    var client: ClientHandshake = .init(client_config);
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;

    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, cipher_suite, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(psk);
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    client.completeWrite();
    const parsed_ch1 = try client_hello.parse(ch_record[frame.header_len..], .{});
    const offered_ticket_age = try firstObfuscatedTicketAge(parsed_ch1);
    try testing.expectEqual(ticket.ticket_age_add, offered_ticket_age);

    var lookup_ctx: PskLookupContext = .{
        .psk = psk,
        .identity = &identity,
        .cipher_suite = cipher_suite,
    };

    var server_keypairs: KeyPairs = try .init(try .generate());
    if (hybrid_group == .secp384r1_mlkem1024) server_keypairs.useP384(try .generate());
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = PskLookupContext.lookup },
            .hybrid_groups = hybrid_groups,
        },
        .{
            .keypairs = server_keypairs,
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supported_suites = &.{cipher_suite};
    try testing.expect(server.core.selectedPsk() == null);

    var server_out: [4096]u8 = undefined;
    const first_server_record = try server.acceptClientHello(ch_record, &server_out);
    const sh_record = try acceptPskServerHello(
        &client,
        &server,
        path,
        first_server_record,
        offered_ticket_age,
        &client_out,
        &server_out,
    );
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expectEqual(@as(u16, 0), server.core.selectedPskIndex().?);
    if (hybrid_group) |group| try testing.expectEqual(group, server.core.negotiatedGroup().?);

    try finishPskResumption(&client, &server, sh_record);
}

fn acceptPskServerHello(
    client: *ClientHandshake,
    server: *ServerHandshake,
    path: PskHandshakePath,
    first_server_record: []const u8,
    offered_ticket_age: u32,
    client_out: []u8,
    server_out: []u8,
) ![]const u8 {
    return switch (path) {
        .direct => first_server_record,
        .hello_retry_request => blk: {
            try testing.expect(server.core.selectedPsk() == null);
            var hrr_record: [4096]u8 = undefined;
            @memcpy(hrr_record[0..first_server_record.len], first_server_record);
            const event = try client.handleRecord(
                hrr_record[0..first_server_record.len],
                client_out,
            );
            const ch2_record = switch (event) {
                .write => |record| record,
                else => return error.UnexpectedEvent,
            };
            client.completeWrite();
            const parsed_ch2 = try client_hello.parse(ch2_record[frame.header_len..], .{});
            try testing.expect(parsed_ch2.psk_ext != null);
            try testing.expectEqual(offered_ticket_age, try firstObfuscatedTicketAge(parsed_ch2));
            try testing.expect(!parsed_ch2.offered_early_data);
            break :blk try server.acceptClientHello(ch2_record, server_out);
        },
    };
}

fn finishPskResumption(
    client: *ClientHandshake,
    server: *ServerHandshake,
    sh_record: []const u8,
) !void {
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    try client.processServerHello(sh_record[frame.header_len..]);
    try testing.expect(client.core.serverSelectedPsk());

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const ev = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(server.isConnected());

    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
    const server_app = try server.sendApplicationData("pong", &server_out);
    var server_app_mut: [128]u8 = undefined;
    @memcpy(server_app_mut[0..server_app.len], server_app);
    const app_ev = try client.handleRecord(server_app_mut[0..server_app.len], &client_out);
    try testing.expectEqualStrings("pong", app_ev.application_data);
}

// RFC 8446 §4.1.3, §2.2 — PSK fast-path authentication gate. A client that
// offered a resumption ticket but whose server did NOT select it gets pure-
// DHE handshake keys and must receive a full authenticated flight
// (Certificate + CertificateVerify + Finished). The bare-Finished fast path
// (no cert) is only legal when the server actually selected the PSK.
// Regression for the server-authentication-bypass found by the Glasswing H4
// hunt: the old guard checked `offered_psk` (client offered) instead of
// `server_selected_psk` (server selected), letting an active MITM forge a
// bare Finished and skip server authentication entirely.
test "PSK fast-path rejects bare Finished when server did NOT select PSK" {
    const psk_bytes: [32]u8 = @splat(0x42);
    const identity_bytes = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity_bytes);
    ticket.psk.appendSliceAssumeCapacity(&psk_bytes);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } });
    client.completeWrite();

    // Server with NO psk_lookup: it ignores the PSK offer, selects no identity,
    // and does a full ephemeral (EC)DHE handshake. This models both a benign
    // server that declined resumption and an active MITM without the PSK.
    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    // The server did NOT select the PSK.
    try testing.expect(!client.core.serverSelectedPsk());

    // Empty EncryptedExtensions handshake plaintext (as processHandshakeRecord
    // would feed after record decryption).
    const empty_ee = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    try client.processFlight(&empty_ee, client.core.policy);
    try testing.expectEqual(ClientHandshake.State.wait_cert_or_cr, client.state());

    // A bare Finished must be rejected — the server must send a full
    // authenticated flight since it declined the PSK.
    const bad_finished: [4 + 32]u8 = .{ 0x14, 0x00, 0x00, 0x20 } ++ @as([32]u8, @splat(0xaa));
    try testing.expectError(
        error.UnexpectedMessage,
        client.processFlight(&bad_finished, client.core.policy),
    );
    try testing.expectEqual(ClientHandshake.State.wait_cert_or_cr, client.state());
    try testing.expect(client.state() != .wait_cv);
}

// RFC 8446 §4.2.10, §7.1 — in-memory 0-RTT: the client offers early_data
// with a PSK and sends 0-RTT data encrypted under the client_early_traffic_
// secret; the server decrypts it with the early traffic key, then the handshake
// completes normally. Exercises the early traffic key derivation + record flow.
test "in-memory 0-RTT early data uses the resumption limit epoch" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .record_size_limit = 16385,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();

    // RFC 8449 §4 — the resumed handshake advertises 512 below, but early
    // data belongs to the resumption epoch and may exceed that new limit.
    const early_plaintext: [600]u8 = @splat(0x42);
    var early_buf: [1024]u8 = undefined;
    const early_record = try client.sendEarlyData(&early_plaintext, &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            out.max_early_data_size = 16384;
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .record_size_limit = 512,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expect(server.early_rx != null);

    // The server decrypts the 0-RTT data with the early traffic key.
    var early_rx_buf: [1024]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    const early_ev = try server.handleRecord(early_rx_buf[0..early_record.len], &server_out);
    try testing.expectEqualSlices(u8, &early_plaintext, early_ev.application_data);

    // The server sends its flight (EE + Finished for PSK resumption).
    // Process the ServerHello via handleRecord (plaintext handshake record).
    const sh_ev = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    _ = sh_ev; // ServerHello is processed, handshake keys installed.

    // Send the authenticated flight.
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_flight_ev = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (client_flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    // RFC 8446 §4.5 — the client sends EndOfEarlyData (under early_tx) then
    // Finished (under handshake tx) as two coalesced records. Feed them to
    // the server one at a time via handleRecord so the server routes the
    // EndOfEarlyData through early_rx and the Finished through the handshake
    // key.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    var feed_pos: usize = 0;
    // First record: EndOfEarlyData (encrypted under early traffic key).
    {
        const hdr = try frame.parseHeader(client_out_mut[feed_pos..]);
        const rec_len = frame.header_len + hdr.length();
        const eoe_ev = try server.handleRecord(
            client_out_mut[feed_pos..][0..rec_len],
            &server_out,
        );
        try testing.expectEqual(Event.none, eoe_ev);
        feed_pos += rec_len;
    }
    // Second record: client Finished (encrypted under handshake traffic key).
    {
        const hdr = try frame.parseHeader(client_out_mut[feed_pos..]);
        const rec_len = frame.header_len + hdr.length();
        const fin_ev = try server.handleRecord(
            client_out_mut[feed_pos..][0..rec_len],
            &server_out,
        );
        try testing.expectEqual(Event.none, fin_ev);
        feed_pos += rec_len;
    }
    try testing.expect(feed_pos == client_finished.len);
    try testing.expect(server.isConnected());
    try testing.expect(server.core.endOfEarlyDataReceived());
    // RFC 8446 §7.1 — the early receive key is cryptographically dead after
    // EndOfEarlyData; it must be dropped at the key-change boundary.
    try testing.expect(server.early_rx == null);

    // Post-handshake app data round-trip.
    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
}

// RFC 8446 §4.2.10, §4.5, §5.2 — accepted early-data authentication failures
// require bad_record_mac. Authenticated malformed EndOfEarlyData stays unexpected_message.
test "0-RTT: accepted early data distinguishes authentication and handshake errors" {
    const Lookup = struct {
        fn lookup(_: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            if (!mem.eql(u8, query.identity, "early-ticket")) return false;
            out.* = .init(&(@as([32]u8, @splat(0x42))), .aes_128_gcm_sha256);
            out.max_early_data_size = 1024;
            return true;
        }
    };
    const Fault = enum { corrupt_tag, malformed_handshake };
    for ([_]Fault{ .corrupt_tag, .malformed_handshake }) |fault| {
        var client: ClientHandshake = .init(.{
            .leaf_key_storage = &test_client_leaf_key_storage,
            .keypairs = try .init(try .generate()),
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
        });
        defer client.deinit();
        client.core.policy.insecure_no_chain_anchor = true;
        var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
        ticket.identity.appendSliceAssumeCapacity("early-ticket");
        ticket.psk.appendSliceAssumeCapacity(&(@as([32]u8, @splat(0x42))));
        var client_out: [4096]u8 = undefined;
        const ch = try client.startWithPsk(&client_out, .{ .resumption = .{
            .ticket = &ticket,
            .age_ms = 0,
            .early_data = .offer,
        } });
        client.completeWrite();
        var context: u8 = 0;
        var server: ServerHandshake = .init(
            .{
                .psk_lookup = .{ .context = &context, .lookup = Lookup.lookup },
            },
            .{
                .keypairs = try .init(try .generate()),
                .random = .zero,
            },
        );
        defer server.deinit();
        var server_out: [4096]u8 = undefined;
        const sh = try server.acceptClientHello(ch, &server_out);
        server.completeWrite();
        try testing.expect(server.early_rx != null);
        _ = try client.handleRecord(server_out[0..sh.len], &client_out);
        var wire_buf: [128]u8 = undefined;
        const wire = switch (fault) {
            .corrupt_tag => try client.sendEarlyData("early payload", &wire_buf),
            .malformed_handshake => try client.early_tx.?.encrypt(
                .handshake,
                &.{ @backingInt(HandshakeType.end_of_early_data), 0, 0, 1 },
                &wire_buf,
            ),
        };
        client.completeWrite();
        if (fault == .corrupt_tag) wire_buf[wire.len - 1] ^= 1;
        var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
        defer signer.deinit();
        var plaintext: [4096]u8 = undefined;
        const flight = try sendAuthenticatedScenario(
            &server,
            &.{serverEcdsaCertDer()},
            signer.signer(),
            &plaintext,
            &server_out,
        );
        server.completeWrite();
        _ = try client.handleRecord(server_out[0..flight.len], &client_out);
        try testing.expect(client.core.earlyDataAccepted());
        const failure = if (server.handleRecord(wire_buf[0..wire.len], &server_out)) |_|
            return error.ExpectedFailure
        else |err|
            err;
        const description: alert.Description = switch (fault) {
            .corrupt_tag => .bad_record_mac,
            .malformed_handshake => .unexpected_message,
        };
        try testing.expectEqual(description, alert.alertForError(failure).?);
        try testing.expectEqual(switch (fault) {
            .corrupt_tag => error.AuthenticationFailed,
            .malformed_handshake => error.UnexpectedMessage,
        }, failure);
    }
}

// RFC 8446 §4.2.10 — server rejects 0-RTT early data exceeding
// max_early_data_size with unexpected_message.
test "0-RTT: server rejects early data exceeding max_early_data_size" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 10);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            out.max_early_data_size = 10;
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_rx != null);

    // Send 20 bytes of early data, exceeding the 10-byte limit.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("01234567890123456789", &early_buf);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(early_rx_buf[0..early_record.len], &early_rx_buf),
    );
}

// RFC 8446 §4.2.10 — max_early_data_size is an absolute byte limit even when
// the configured limit is maxInt(u32); accounting must not saturate and accept
// bytes beyond the remaining budget.
test "0-RTT: max u32 early-data limit rejects bytes beyond remaining budget" {
    var server: ServerHandshake = .init(.{}, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();
    server.core.phase = .{ .wait_server_hello = .{
        .selected_alpn = "",
        .ticket_compatibility = .unavailable,
        .selected_group = null,
        .client_record_size_limit = null,
        .offered_groups = .empty,
        .offered_signature_schemes = .empty,
        .offered_cert_signature_schemes = .empty,
        .selected_psk = null,
        .pending_psk_secret = .empty,
        .psk_status = .not_selected,
        .client_hello_digest = @splat(0),
        .retry_psk = .none,
        .early_data = .{ .accepted = .{
            .secret = @splat(0),
            .len = 0,
            .limit = std.math.maxInt(u32),
            .received = std.math.maxInt(u32) - 1,
            .end = .pending,
        } },
    } };

    try testing.expectError(error.UnexpectedMessage, server.core.receiveEarlyData(2));
    try testing.expectEqual(std.math.maxInt(u32) - 1, server.core.earlyDataReceived());
}

// RFC 8446 §4.2.10 — when no PSK is selected (psk_lookup returns null),
// early_rx is not installed and the server declines the early_data offer.
// 0-RTT records already in flight fail deprotection under the handshake
// traffic key; the server skips them (bounded) until the first record
// deprotects successfully, so the ordinary 1-RTT handshake still completes.
test "0-RTT: no PSK selected means early data is skipped and 1-RTT completes" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();

    // Server with a PSK lookup that never matches — no PSK selected.
    const NoMatch = struct {
        fn l(_: *anyopaque, _: *const PskQuery, _: *PskEntry) bool {
            return false;
        }
    };
    var no_match: NoMatch = .{};
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &no_match, .lookup = NoMatch.l },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.core.selectedPsk() == null);
    // The offer was declined with records already in flight: skip mode on.
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    // Send 0-RTT data — the server holds no early key, so the record fails
    // deprotection under the handshake key and is discarded, not aborted.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
    // The failed trial counts its wire payload and advances nothing: the
    // handshake-key receive sequence stays at 0 for the real second flight.
    try testing.expectEqual(
        @as(u32, @intCast(early_record.len - frame.header_len)),
        server.core.earlyDataSkipBytes(),
    );
    try testing.expectEqual(@as(u64, 0), server.rx.seq);
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    // The client processes the ServerHello and the authenticated flight,
    // then emits its Finished under the handshake traffic key.
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_flight_ev = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (client_flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    // The first record that deprotects under the handshake key is the start
    // of the client's second flight: the Finished verifies and the server
    // completes the 1-RTT handshake despite the skipped early record.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(client_out_mut[0..client_finished.len], &server_out),
    );
    try testing.expect(server.isConnected());
    // Skip mode ended for good at the first successful deprotection.
    try testing.expect(server.core.earlyDataSkipWindow() == .off);
}

// RFC 8446 §4.2.10 — a ClientHello that fails after PSK selection must not
// leave its credential or 0-RTT key behind (#160): processClientHelloMessage
// is transactional, so a following plain ClientHello negotiates purely from
// its own contents.
test "0-RTT: failed ClientHello after PSK selection resets negotiation state" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client1: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client1.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    // An all-zero share fails after PSK selection and early-key installation.
    if (comptime root.capabilities.supportsGroup(.client, .x25519)) {
        client1.core.keypairs.?.x25519.public_key = .zero;
    } else {
        client1.core.keypairs.?.p256.public_key = .zero;
        client1.core.keypairs.?.p256.public_key.data[0] = 0x04;
    }
    var client1_out: [4096]u8 = undefined;
    const ch1_record = try client1.startWithPsk(&client1_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client1.completeWrite();

    // 0-RTT record keyed under the failed attempt's early traffic key.
    var early_buf: [256]u8 = undefined;
    const early_record = try client1.sendEarlyData("hello 0-rtt", &early_buf);
    client1.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            out.max_early_data_size = 16384;
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;

    // CH1 fails late, after PSK selection and 0-RTT key installation.
    try testing.expectError(
        error.IdentityElement,
        server.acceptClientHello(ch1_record, &server_out),
    );
    // Transactional reset: no stale PSK, no live 0-RTT key, no stale limit.
    try testing.expect(server.core.selectedPsk() == null);
    try testing.expect(server.early_rx == null);
    try testing.expectEqual(@as(?u32, null), server.core.earlyDataLimit());
    try testing.expectEqual(.wait_ch, server.state());

    // A plain ClientHello2 without pre_shared_key negotiates from its own
    // contents: the ServerHello carries no pre_shared_key extension.
    var client2: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client2.deinit();
    client2.core.policy.insecure_no_chain_anchor = true;
    var client2_out: [4096]u8 = undefined;
    const ch2_record = try client2.start(&client2_out);
    client2.completeWrite();

    const sh_record = try server.acceptClientHello(ch2_record, &server_out);
    try testing.expect(server.core.selectedPsk() == null);
    try testing.expect(server.early_rx == null);
    const sh_header = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..sh_header.length()]);
    try testing.expectEqual(@as(?u16, null), sh.selected_identity);
    // A fresh client accepts the ServerHello: no unsolicited pre_shared_key.
    _ = try client2.handleRecord(server_out[0..sh_record.len], &client2_out);

    // The 0-RTT record keyed under the failed CH1 attempt is rejected, not
    // surfaced as application_data.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectError(
        error.AuthenticationFailed,
        server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
}

// RFC 8446 §4.2.10 — the server MUST NOT accept early data when the ticket's
// cipher suite differs from the negotiated suite, even within the same hash
// family (#161). The PSK is still accepted for resumption; the in-flight
// 0-RTT record is skipped by trial-deprotection.
test "0-RTT: ticket suite mismatch declines early data" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(
        0x262a6494,
        0,
        .chacha20_poly1305_sha256,
        16384,
    );
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .chacha20_poly1305_sha256);
            out.max_early_data_size = 16384;
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    // The server no longer enables the ticket's suite: same hash family, so
    // the binder verifies and the PSK is selected, but the exact-suite
    // precondition of §4.2.10 fails. The old suite represents a ticket that
    // predates the current profile when ChaCha20-Poly1305 is unavailable.
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .supported_suites = &.{.aes_128_gcm_sha256},
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(.aes_128_gcm_sha256, server.core.selectedSuite().?);
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expect(server.early_rx == null);
    try testing.expectEqual(@as(?u32, null), server.core.earlyDataLimit());
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
}

// RFC 8446 §4.2.10 — the server MUST NOT accept early data when the ticket's
// ALPN differs from the selected ALPN (#161). The PSK is still accepted for
// resumption; the in-flight 0-RTT record is skipped.
test "0-RTT: ticket ALPN mismatch declines early data" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .alpn_protocols = &.{ "proto-a", "proto-b" },
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            out.max_early_data_size = 16384;
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    // Server preference selects proto-b; the ticket's proto-a does not match.
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .alpn_protocols = &.{"proto-b"},
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqualStrings("proto-b", server.core.selectedAlpn().?);
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
}

// RFC 8446 §4.2.10 — matching suite, matching ALPN, and first identity
// accept early data; the 0-RTT record decrypts (#161).
test "0-RTT: matching suite, ALPN, and first identity accept early data" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .alpn_protocols = &.{"proto-a"},
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            out.max_early_data_size = 16384;
            out.alpn = "proto-a";
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .alpn_protocols = &.{"proto-a"},
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expectEqual(@as(u16, 0), server.core.selectedPskIndex().?);
    try testing.expect(server.early_rx != null);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    const early_ev = try server.handleRecord(early_rx_buf[0..early_record.len], &server_out);
    try testing.expectEqualStrings("hello 0-rtt", early_ev.application_data);
}

/// Rebuild a single-identity ClientHello produced by
/// ClientHandshake.startWithPsk with `dummy_identity` prepended to the
/// identities vector, recomputing the real identity's binder over the
/// modified transcript (RFC 8446 §4.2.11.2). The dummy's binder is zeroes:
/// the lookup resolves no entry for it, so it is skipped unverified.
fn chWithPrependedPskIdentity(
    out: []u8,
    ch_msg: []const u8,
    dummy_identity: []const u8,
    psk: []const u8,
) ![]const u8 {
    const parsed = try client_hello.parse(ch_msg, .{});
    const psk_ext = parsed.psk_ext.?;
    var iter: client_hello.PskOfferIter = try .init(psk_ext);
    const real = (try iter.next()).?;
    // The iterator skips ticket ages; zero is fine because the binder below
    // is recomputed over the modified message either way.

    // pre_shared_key is the last extension: the message ends with it, and
    // its 4-byte extension header precedes ext_data.
    const ext_start = (@intFromPtr(psk_ext.ptr) - @intFromPtr(ch_msg.ptr)) - 4;
    const identities_len = (2 + dummy_identity.len + 4) + (2 + real.identity.len + 4);
    const binders_len = (1 + 32) + (1 + 32);
    const ext_data_len = 2 + identities_len + 2 + binders_len;
    const new_len = ext_start + 4 + ext_data_len;
    if (out.len < new_len) return error.BufferTooShort;

    @memcpy(out[0..ext_start], ch_msg[0..ext_start]);
    var w: wiremod.Writer = .init(out[ext_start..new_len]);
    w.appendAssumeCapacity(u16, 0x0029); // ExtensionType.pre_shared_key
    w.appendAssumeCapacity(u16, @intCast(ext_data_len));
    w.appendAssumeCapacity(u16, @intCast(identities_len));
    w.appendAssumeCapacity(u16, @intCast(dummy_identity.len));
    w.appendSliceAssumeCapacity(dummy_identity);
    w.appendAssumeCapacity(u32, 0);
    w.appendAssumeCapacity(u16, @intCast(real.identity.len));
    w.appendSliceAssumeCapacity(real.identity);
    w.appendAssumeCapacity(u32, 0);
    w.appendAssumeCapacity(u16, @intCast(binders_len));
    w.appendAssumeCapacity(u8, 32);
    w.appendSliceAssumeCapacity(&@as([32]u8, @splat(0)));
    w.appendAssumeCapacity(u8, 32);
    const real_binder_pos = ext_start + w.end;
    w.appendSliceAssumeCapacity(&@as([32]u8, @splat(0)));

    // Patch the enclosing vector lengths: handshake body (u24) and the
    // extensions vector (u16), located by walking the fixed CH prefix.
    memx.writeInt(u24, out[1..][0..3], @intCast(new_len - 4));
    var pos: usize = 4 + 2 + 32;
    pos += 1 + out[pos]; // legacy_session_id
    pos += 2 + memx.readInt(u16, out[pos..][0..2]); // cipher_suites
    pos += 1 + out[pos]; // compression_methods
    const old_ext_list_len = memx.readInt(u16, out[pos..][0..2]);
    memx.writeInt(u16, out[pos..][0..2], @intCast(old_ext_list_len + new_len - ch_msg.len));

    // Recompute the real binder over the modified truncated ClientHello.
    const rebuilt = try client_hello.parse(out[0..new_len], .{});
    const H = hkdf.HkdfSha256;
    const early = H.pskEarlySecret(psk);
    const binder_key = H.resumptionBinderKey(early);
    const fin_key = H.finishedKey(.{ .data = binder_key.data });
    var transcript: Sha256 = .init(.{});
    transcript.update(out[0..rebuilt.binders_offset]);
    const digest = transcript.peek();
    var th: H.TranscriptHash = undefined;
    @memcpy(th.data[0..], digest[0..]);
    const binder = H.binder(fin_key, &th);
    @memcpy(out[real_binder_pos..][0..32], &binder);
    return out[0..new_len];
}

// RFC 8446 §4.2.10 — the server MUST NOT accept early data unless it selected
// the first offered PSK identity (#161). The first identity resolves to no
// lookup entry, so the second is selected; the offer is declined and the
// in-flight 0-RTT record is skipped.
test "0-RTT: selected identity index above zero declines early data" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    // Prepend an unknown identity so the real one is selected at index 1.
    var ch_buf: [4096]u8 = undefined;
    const ch_msg = try chWithPrependedPskIdentity(
        &ch_buf,
        ch_record[frame.header_len..],
        "unknown-ticket",
        &psk.data,
    );
    var ch2_record: [4096]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(ch_msg.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..ch_msg.len], ch_msg);

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            out.max_early_data_size = 16384;
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch2_record[0 .. frame.header_len + ch_msg.len], &server_out);
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expectEqual(@as(u16, 1), server.core.selectedPskIndex().?);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
}

// RFC 8446 §4.2.10 — ordinary policy decline: the PSK is selected but its
// ticket entry permits no early data, so early_rx is never installed while
// the client (whose own ticket copy advertised 0-RTT) already has records in
// flight under the early traffic key. The server skips each one by
// trial-deprotection with the handshake key and the 1-RTT resumption
// handshake completes. The two failed trials prove the receive sequence and
// AEAD context survive discarded records: the real Finished still
// deprotects at sequence 0.
test "0-RTT: declined early records in flight are skipped and 1-RTT completes" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    // The client's ticket copy permits 0-RTT, so it offers early_data and
    // installs early_tx; the server's lookup entry has max_early_data_size
    // null, so the offer is declined.
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    try testing.expect(client.early_tx != null);

    // Two 0-RTT records are already in flight when the decline happens.
    var early_buf: [256]u8 = undefined;
    const early_one = try client.sendEarlyData("early one", &early_buf);
    client.completeWrite();
    var early_two_buf: [256]u8 = undefined;
    const early_two = try client.sendEarlyData("early two", &early_two_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    // Both early records fail handshake-key deprotection and are discarded.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_one.len], early_one);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_one.len], &server_out),
    );
    @memcpy(early_rx_buf[0..early_two.len], early_two);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_two.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, @intCast(early_one.len + early_two.len - 2 * frame.header_len)),
        server.core.earlyDataSkipBytes(),
    );
    try testing.expectEqual(@as(u64, 0), server.rx.seq);

    // Server flight: EE without early_data + Finished (PSK resumption).
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_flight_ev = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (client_flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());
    // The client saw the decline and cleared its early key.
    try testing.expect(client.early_tx == null);
    try testing.expect(!client.core.earlyDataAccepted());

    // The Finished is the first handshake-key record: it deprotects at
    // sequence 0 (both trials left the counter alone) and completes the
    // handshake with no EndOfEarlyData expected.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(client_out_mut[0..client_finished.len], &server_out),
    );
    try testing.expect(server.isConnected());
    try testing.expect(server.core.earlyDataSkipWindow() == .off);
    try testing.expect(!server.core.endOfEarlyDataReceived());

    // Post-handshake application data round-trips on the 1-RTT keys.
    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
}

// RFC 8446 §4.2.10 — a server that requires fresh client authentication
// declines the PSK (no early key is installed) and runs the full certificate
// handshake. The client's already-in-flight 0-RTT record is skipped and the
// authenticated 1-RTT flight (client Certificate + CertificateVerify +
// Finished) completes normally.
test "0-RTT: required client auth declines PSK, skips early data, completes 1-RTT" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "client-auth-ticket";
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.core.credentials = try .init(.init(&.{clientEcdsaCertDer()}), client_signer.signer());
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.server_name.appendSliceAssumeCapacity("ztls.server.test");

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();

    // 0-RTT record already in flight when the server declines the PSK.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Context = struct {
            identity: []const u8,
            psk: []const u8,
        };
        fn lookup(context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, query.identity, ctx.identity)) return false;
            out.* = .init(ctx.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_context: Lookup.Context = .{ .identity = identity, .psk = &psk };
    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    // The required-auth policy declined the PSK: no resumption, no early key,
    // skip mode armed for the in-flight 0-RTT record.
    try testing.expect(server.core.selectedPsk() == null);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
    try testing.expectEqual(@as(u64, 0), server.rx.seq);

    // Full certificate-authenticated server flight (with CertificateRequest).
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var server_signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer server_signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        server_signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_flight = switch (client_event) {
        .write => |write| write,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    // The client flight record (Certificate + CertificateVerify + Finished
    // under the handshake key) deprotects, ends skip mode, and completes the
    // authenticated 1-RTT handshake.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_flight.len], client_out[0..client_flight.len]);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(client_out_mut[0..client_flight.len], &server_out),
    );
    try testing.expect(server.isConnected());
    try testing.expect(!server.isResumed());
    try testing.expect(server.clientCertificate() != null);
    try testing.expect(server.core.earlyDataSkipWindow() == .off);
}

// RFC 8446 §4.2.10 — the decline-skip budget is bounded: records that fail
// handshake-key deprotection are discarded only up to the configured
// ciphertext-byte limit (inclusive); one byte beyond the remaining budget
// aborts the handshake instead of letting a peer stream undecryptable records
// forever. The abort maps to bad_record_mac (§5.2).
test "0-RTT: decline skip budget exhaustion aborts the handshake" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "budget-ticket";
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();

    var early_buf: [256]u8 = undefined;
    const early_one = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();
    var early_two_buf: [256]u8 = undefined;
    const early_two = try client.sendEarlyData("hello 0-rtt", &early_two_buf);
    client.completeWrite();
    // Budget sized to exactly one early record's wire payload: the first
    // record fits, the second does not.
    const skip_limit: u32 = @intCast(early_one.len - frame.header_len);

    // Server with no PSK lookup: the offer is declined with no early key.
    var server: ServerHandshake = .init(
        .{
            .early_data_skip_limit = skip_limit,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_one.len], early_one);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_one.len], &server_out),
    );
    try testing.expectEqual(skip_limit, server.core.earlyDataSkipBytes());

    // Second record: same wire payload, zero budget remaining.
    @memcpy(early_rx_buf[0..early_two.len], early_two);
    try testing.expectError(
        error.EarlyDataSkipLimitExceeded,
        server.handleRecord(early_rx_buf[0..early_two.len], &server_out),
    );
    // The aborted record is not counted and the sequence never moved.
    try testing.expectEqual(skip_limit, server.core.earlyDataSkipBytes());
    try testing.expectEqual(@as(u64, 0), server.rx.seq);
}

// RFC 8446 §4.2.10 — the skip window ends at the first record that
// deprotects under the handshake key; after that, corrupted records are
// ordinary §5.2 authentication failures again, not silently skipped early
// data. A partial handshake message opens the flight (fragment reassembly
// pending), then a corrupted follow-up record must abort.
test "0-RTT: corrupted record after the skip window aborts" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "skip-window-ticket";
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();

    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    // Server with no PSK lookup: declined, no early key, skip mode armed.
    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.core.earlyDataSkipWindow() == .trial_decrypt);

    // The 0-RTT record is skipped.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );

    // The client processes the ServerHello; snapshot its handshake traffic
    // key so the test can craft second-flight records record-by-record.
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var client_hs_tx = try peer_layer.fromClientTx(&client);
    defer client_hs_tx.deinit();

    // First flight record: a partial Certificate handshake message (4-byte
    // header declaring 100 body bytes plus the first 10). It deprotects, ends
    // skip mode, and parks in the fragment reassembly buffer.
    const partial = [_]u8{
        @backingInt(HandshakeType.certificate),
        0,
        0,
        100,
    } ++ @as([10]u8, @splat(0xaa));
    var frag_buf: [256]u8 = undefined;
    const frag_record = try client_hs_tx.encrypt(.handshake, &partial, &frag_buf);
    var frag_rx_buf: [256]u8 = undefined;
    @memcpy(frag_rx_buf[0..frag_record.len], frag_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(frag_rx_buf[0..frag_record.len], &server_out),
    );
    try testing.expect(server.core.earlyDataSkipWindow() == .off);
    try testing.expectEqual(partial.len, server.fin_fallback.len);
    const skipped_before: u32 = server.core.earlyDataSkipBytes();

    // Second flight record, corrupted: an authentication failure past the
    // skip window aborts and drops the pending fragment instead of being
    // discarded as early data.
    var rest_buf: [256]u8 = undefined;
    const rest_record = try client_hs_tx.encrypt(
        .handshake,
        &(@as([90]u8, @splat(0xbb))),
        &rest_buf,
    );
    rest_buf[frame.header_len] ^= 0xff;
    try testing.expectError(
        error.AuthenticationFailed,
        server.handleRecord(rest_buf[0..rest_record.len], &server_out),
    );
    try testing.expectEqual(@as(usize, 0), server.fin_fallback.len);
    // The drop wiped what the fragment held: deinit clears only the used
    // span, so every reset must leave zeroes behind.
    try testing.expect(mem.allEqual(u8, server.fin_fallback.buffer[0..partial.len], 0));
    try testing.expectEqual(skipped_before, server.core.earlyDataSkipBytes());
}

// RFC 8446 §4.2.10 — HelloRetryRequest decline: a client whose ClientHello1
// offered early_data may already have 0-RTT records in flight when the
// server answers with HRR. The server holds no key that can deprotect them,
// so it skips records with an outer content type of application_data while
// ClientHello2 is pending, and the retry handshake completes normally.
test "0-RTT: HRR decline skips in-flight early data and the retry handshake completes" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var group_storage = [1]NamedGroup{group};
    const hybrid_groups: []const NamedGroup = &group_storage;

    const master: hkdf.HkdfSha256.Prk = .init(@splat(0x7d));
    const psk = hkdf.HkdfSha256.resumptionPsk(master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = hybrid_groups, .initial_key_share = null },
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    try testing.expect(client.early_tx != null);

    // 0-RTT record already in flight when the HRR is sent.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .hybrid_groups = hybrid_groups,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supported_suites = &.{.aes_128_gcm_sha256};
    var server_out: [4096]u8 = undefined;
    const hrr_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(.wait_ch, server.state());
    // The HRR declined the early_data offer with records in flight: the
    // outer-content-type skip window is armed while ClientHello2 is pending.
    try testing.expect(server.core.earlyDataSkipWindow() == .await_client_hello2);

    // The in-flight 0-RTT record arrives while ClientHello2 is pending: it is
    // skipped by outer content type, never decrypted.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, @intCast(early_record.len - frame.header_len)),
        server.core.earlyDataSkipBytes(),
    );

    // The client consumes the HRR, invalidates its early key (§4.1.4), and
    // emits ClientHello2 without early_data.
    var hrr_rx: [4096]u8 = undefined;
    @memcpy(hrr_rx[0..hrr_record.len], hrr_record);
    const ch2_event = try client.handleRecord(hrr_rx[0..hrr_record.len], &client_out);
    const ch2_record = switch (ch2_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.early_tx == null);
    const parsed_ch2 = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expect(!parsed_ch2.offered_early_data);

    // ClientHello2 is accepted: the PSK is re-selected over the retry
    // transcript and the skip window is closed for good.
    const sh_record = try server.acceptClientHello(ch2_record, &server_out);
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expect(server.core.earlyDataSkipWindow() == .off);
    try testing.expectEqual(@as(u32, 0), server.core.earlyDataSkipBytes());

    // The resumption handshake completes despite the skipped early record.
    try client.processServerHello(sh_record[frame.header_len..]);
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const flight_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (flight_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try server.processClientFinished(client_out_mut[0..client_finished.len]);
    try testing.expect(server.isConnected());

    // Application-data round trip under the post-retry keys.
    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
}

const AcceptedHrrLookup = struct {
    psk: []const u8,
    identity: []const u8,

    fn get(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
        const self: *AcceptedHrrLookup = @ptrCast(@alignCast(ctx));
        if (!mem.eql(u8, query.identity, self.identity)) return false;
        out.* = .init(self.psk, .aes_128_gcm_sha256);
        out.max_early_data_size = 16384;
        return true;
    }
};

// RFC 8446 §4.2.10, §4.1.4 — an acceptable early-data offer becomes a decline
// when HRR is forced, and already-in-flight records use a fresh bounded skip
// window rather than failing as unexpected application data.
test "0-RTT: acceptable offer forcing HRR skips in-flight early data" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var groups = [1]NamedGroup{group};
    const psk: [32]u8 = @splat(0x42);
    const identity = "accepted-hrr-ticket";
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &groups, .initial_key_share = null },
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    var lookup: AcceptedHrrLookup = .{ .psk = &psk, .identity = identity };
    var server: ServerHandshake = .init(.{
        .psk_lookup = .{ .context = &lookup, .lookup = AcceptedHrrLookup.get },
        .hybrid_groups = &groups,
    }, .{ .keypairs = try .init(try .generate()), .random = .zero });
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(.await_client_hello2, server.core.earlyDataSkipWindow());
    var early_rx: [256]u8 = undefined;
    @memcpy(early_rx[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx[0..early_record.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, @intCast(early_record.len - frame.header_len)),
        server.core.earlyDataSkipBytes(),
    );
}

// RFC 8446 §4.2.10, §5.2 — the decline-skip budget must cover one full
// maximum-size early-data record: 2^14 plaintext + 1 inner content-type
// byte + 16 AEAD tag bytes = 16401 wire payload bytes.
test "0-RTT: default decline-skip budget covers a full max-size early record" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "max-size-ticket";
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();

    // A full maximum-size 0-RTT record is already in flight when the
    // server (no psk_lookup: offer declined) responds.
    var early_plain: [frame.max_plaintext_len]u8 = @splat(0xaa);
    var early_buf: [max_out_len]u8 = undefined;
    const early_record = try client.sendEarlyData(&early_plain, &early_buf);
    client.completeWrite();
    try testing.expectEqual(
        @as(usize, frame.header_len + frame.max_plaintext_len + 1 + 16),
        early_record.len,
    );

    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_rx == null);

    // The max-size record fits inside the default budget and is skipped.
    var early_rx_buf: [max_out_len]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, frame.max_plaintext_len + 1 + 16),
        server.core.earlyDataSkipBytes(),
    );

    // The 1-RTT handshake still completes after the skipped record.
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const flight_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (flight_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try server.processClientFinished(client_out_mut[0..client_finished.len]);
    try testing.expect(server.isConnected());
}

const hrr_decline_identity = [_]u8{ 0x3a, 0x5e, 0x11, 0x97, 0x64, 0x2f };
const hrr_decline_psk: [32]u8 = @splat(0x5c);

const HrrDeclineSetup = struct {
    /// One in-flight 0-RTT record from the client (borrows `early_buf`).
    early_record: []const u8,
    /// The HelloRetryRequest record the server emitted (borrows `hrr_buf`).
    hrr_record: []const u8,
};

/// RFC 8446 §4.2.10 — drive a ClientHello1 that offers early_data into a
/// HelloRetryRequest decline. The engines must already be configured as a
/// hybrid-HRR pair (the client advertises `groups` without an initial
/// key_share, the server lists the same group) with no server psk_lookup, so
/// the offer is declined outright and the server answers with HRR. Afterwards
/// the server waits for ClientHello2 with the early-data skip window armed.
fn setupHrrEarlyDataDecline(
    ticket: *ClientHandshake.SessionTicket,
    client: *ClientHandshake,
    server: *ServerHandshake,
    client_out: []u8,
    server_out: []u8,
    early_buf: []u8,
    hrr_buf: []u8,
) !HrrDeclineSetup {
    // The client borrows this storage through ClientHello2 and Finished.
    ticket.* = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&hrr_decline_identity);
    ticket.psk.appendSliceAssumeCapacity(&hrr_decline_psk);
    const ch_record = try client.startWithPsk(client_out, .{ .resumption = .{
        .ticket = ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    const early_record = try client.sendEarlyData("hello 0-rtt", early_buf);
    client.completeWrite();
    const hrr_record = try server.acceptClientHello(ch_record, server_out);
    @memcpy(hrr_buf[0..hrr_record.len], hrr_record);
    return .{
        .early_record = early_buf[0..early_record.len],
        .hrr_record = hrr_buf[0..hrr_record.len],
    };
}

// RFC 8446 §4.2.10 — the HRR decline-skip budget is bounded exactly like the
// 1-RTT path: outer application_data records are discarded only up to the
// configured wire-byte budget (inclusive), and the first record that does
// not fit aborts with EarlyDataSkipLimitExceeded (bad_record_mac) instead of
// letting a peer stream undecryptable records forever.
test "0-RTT: HRR decline skip budget exhaustion aborts the handshake" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var group_storage = [1]NamedGroup{group};
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &group_storage, .initial_key_share = null },
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    // Budget sized to exactly one "hello 0-rtt" record's wire payload:
    // plaintext + inner content type + AEAD tag.
    const skip_limit: u32 = @intCast("hello 0-rtt".len + 1 + aead.tag_len);
    var server: ServerHandshake = .init(
        .{
            .hybrid_groups = &group_storage,
            .early_data_skip_limit = skip_limit,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var early_buf: [256]u8 = undefined;
    var hrr_buf: [4096]u8 = undefined;
    var ticket: ClientHandshake.SessionTicket = undefined;
    const setup = try setupHrrEarlyDataDecline(
        &ticket,
        &client,
        &server,
        &client_out,
        &server_out,
        &early_buf,
        &hrr_buf,
    );
    try testing.expect(server.core.earlyDataSkipWindow() == .await_client_hello2);

    // The first record fits the budget exactly (inclusive boundary).
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..setup.early_record.len], setup.early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..setup.early_record.len], &server_out),
    );
    try testing.expectEqual(skip_limit, server.core.earlyDataSkipBytes());

    // A second same-size record does not: the window is exhausted.
    var early_two_buf: [256]u8 = undefined;
    const early_two = try client.sendEarlyData("hello 0-rtt", &early_two_buf);
    client.completeWrite();
    @memcpy(early_rx_buf[0..early_two.len], early_two);
    try testing.expectError(
        error.EarlyDataSkipLimitExceeded,
        server.handleRecord(early_rx_buf[0..early_two.len], &server_out),
    );
    // The aborted record is not counted.
    try testing.expectEqual(skip_limit, server.core.earlyDataSkipBytes());
}

// RFC 8446 §4.2.10, §5.2 — while the HRR skip window is open, an outer
// application_data record whose payload cannot be an encrypted TLS 1.3
// record (zero length, or one AEAD tag or less) is malformed input, not
// skippable early data: it aborts with RecordTooShort, consumes no budget,
// and does not close the window, so a zero-length record stream cannot burn
// skips (or force a window exit) for free.
test "0-RTT: HRR decline skip rejects malformed application_data records" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var group_storage = [1]NamedGroup{group};
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &group_storage, .initial_key_share = null },
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var server: ServerHandshake = .init(
        .{
            .hybrid_groups = &group_storage,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var early_buf: [256]u8 = undefined;
    var hrr_buf: [4096]u8 = undefined;
    var ticket: ClientHandshake.SessionTicket = undefined;
    const setup = try setupHrrEarlyDataDecline(
        &ticket,
        &client,
        &server,
        &client_out,
        &server_out,
        &early_buf,
        &hrr_buf,
    );

    // Zero-length application_data: five header bytes, no payload.
    var zero_len = [_]u8{
        @backingInt(frame.ContentType.application_data),
        0x03,
        0x03,
        0x00,
        0x00,
    };
    try testing.expectError(error.RecordTooShort, server.handleRecord(&zero_len, &server_out));

    // Tag-only payload: 16 bytes cannot hold an AEAD tag plus the inner
    // content-type byte a valid encrypted record needs.
    const tag_zeros: [aead.tag_len]u8 = @splat(0);
    var tag_only = [_]u8{
        @backingInt(frame.ContentType.application_data),
        0x03,
        0x03,
        0x00,
        aead.tag_len,
    } ++ tag_zeros;
    try testing.expectError(error.RecordTooShort, server.handleRecord(&tag_only, &server_out));

    // Neither malformed record consumed budget nor closed the window: the
    // real early record is still skipped afterwards.
    try testing.expectEqual(@as(u32, 0), server.core.earlyDataSkipBytes());
    try testing.expect(server.core.earlyDataSkipWindow() == .await_client_hello2);
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..setup.early_record.len], setup.early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..setup.early_record.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, @intCast(setup.early_record.len - frame.header_len)),
        server.core.earlyDataSkipBytes(),
    );
}

// RFC 8446 §4.2.10 — ClientHello2 closes the HRR skip window for good:
// afterwards application_data is no longer skippable early data, and a record
// that fails deprotection under the handshake key is an ordinary §5.2
// authentication failure.
test "0-RTT: HRR skip window closes at ClientHello2" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var group_storage = [1]NamedGroup{group};
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &group_storage, .initial_key_share = null },
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var server: ServerHandshake = .init(
        .{
            .hybrid_groups = &group_storage,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var early_buf: [256]u8 = undefined;
    var hrr_buf: [4096]u8 = undefined;
    var ticket: ClientHandshake.SessionTicket = undefined;
    const setup = try setupHrrEarlyDataDecline(
        &ticket,
        &client,
        &server,
        &client_out,
        &server_out,
        &early_buf,
        &hrr_buf,
    );

    // One early record is skipped while the window is open.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..setup.early_record.len], setup.early_record);
    try testing.expectEqual(
        Event.none,
        try server.handleRecord(early_rx_buf[0..setup.early_record.len], &server_out),
    );
    try testing.expect(server.core.earlyDataSkipWindow() == .await_client_hello2);

    // The client consumes the HRR and emits ClientHello2 (no early_data,
    // §4.1.2/§4.2.10).
    var hrr_rx: [4096]u8 = undefined;
    @memcpy(hrr_rx[0..setup.hrr_record.len], setup.hrr_record);
    const ch2_event = try client.handleRecord(hrr_rx[0..setup.hrr_record.len], &client_out);
    const ch2_record = switch (ch2_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    const parsed_ch2 = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expect(!parsed_ch2.offered_early_data);

    // ClientHello2 closes the window and resets the accounting.
    _ = try server.acceptClientHello(ch2_record, &server_out);
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expect(server.core.earlyDataSkipWindow() == .off);
    try testing.expectEqual(@as(u32, 0), server.core.earlyDataSkipBytes());

    // A subsequent application_data record is not skipped: garbage fails
    // deprotection under the handshake key and aborts.
    var garbage_buf: [64]u8 = @splat(0xcc);
    const garbage_header: frame.Header = .init(.application_data, 29);
    garbage_header.write(garbage_buf[0..frame.header_len]);
    try testing.expectError(
        error.AuthenticationFailed,
        server.handleRecord(&garbage_buf, &server_out),
    );
    try testing.expectEqual(@as(u32, 0), server.core.earlyDataSkipBytes());
}

// RFC 8446 §4.2.10, §4.5 — server declines 0-RTT (PSK selected but
// max_early_data_size=null so early_rx not installed). EE omits early_data.
// The client detects the absence, clears early_tx, and sends no EndOfEarlyData.
test "0-RTT: server declines, client sends no EndOfEarlyData" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    // Ticket has max_early_data_size so the client installs early_tx and
    // offers early_data. The server's PSK lookup will return
    // max_early_data_size=null, declining 0-RTT.
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();
    try testing.expect(client.early_tx != null);

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expect(server.early_rx == null);

    // Process ServerHello on the client.
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);

    // Send the authenticated flight (EE without early_data + cert + CV + Fin).
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_flight_ev = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (client_flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    // The client should have cleared early_tx (server declined 0-RTT).
    try testing.expect(client.early_tx == null);
    try testing.expect(!client.core.earlyDataAccepted());

    // The server should NOT expect EndOfEarlyData (early_rx was never
    // installed). Feed the client Finished directly — no EndOfEarlyData.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try server.processClientFinished(client_out_mut[0..client_finished.len]);
    try testing.expect(server.isConnected());
    try testing.expect(!server.core.endOfEarlyDataReceived());
}

// RFC 8446 §4.5 — servers MUST NOT send EndOfEarlyData. The client rejects
// a server-sent EndOfEarlyData with unexpected_message.
test "0-RTT: client rejects server-sent EndOfEarlyData" {
    // Construct a fake EE flight with an end_of_early_data message appended.
    // After EE is processed the client advances to wait_cert_or_cr, which
    // rejects any handshake type other than certificate/certificate_request/
    // finished (RFC 8446 §4.5: servers MUST NOT send EndOfEarlyData).
    var ee_buf: [256]u8 = undefined;
    const ee_msg = try encrypted_extensions.encode(&ee_buf, null, false, null);

    var flight_buf: [512]u8 = undefined;
    @memcpy(flight_buf[0..ee_msg.len], ee_msg);
    flight_buf[ee_msg.len] = @backingInt(HandshakeType.end_of_early_data);
    flight_buf[ee_msg.len + 1] = 0;
    flight_buf[ee_msg.len + 2] = 0;
    flight_buf[ee_msg.len + 3] = 0;
    const flight = flight_buf[0 .. ee_msg.len + 4];

    // Set up a client in wait_ee state via processFlight.
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var out: [4096]u8 = undefined;
    _ = try client.start(&out);
    client.completeWrite();

    // The client state machine rejects end_of_early_data in the server flight
    // because, after EE, the wait_cert_or_cr state does not accept it.
    try testing.expectError(
        error.UnexpectedMessage,
        client.processFlight(flight, client.core.policy),
    );
}

// RFC 8446 §4.5 — if the server accepted 0-RTT, the public processClientFinished
// entry point MUST reject a Finished that arrives before EndOfEarlyData, the
// same gate handleWaitClientFinished enforces. A caller using the direct API
// must not be able to accept a non-compliant 0-RTT client flight.
test "0-RTT: processClientFinished rejects Finished before EndOfEarlyData" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } });
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, query: *const PskQuery, out: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!mem.eql(u8, query.identity, self.identity)) return false;
            out.* = .init(self.psk, .aes_128_gcm_sha256);
            out.max_early_data_size = 16384;
            return true;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_rx != null);
    try testing.expect(!server.core.endOfEarlyDataReceived());

    // Send the server flight to reach wait_client_finished with early_rx still
    // installed (EndOfEarlyData not yet received).
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    _ = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    try testing.expect(server.early_rx != null);
    try testing.expect(!server.core.endOfEarlyDataReceived());

    // A direct Finished via the public API is rejected before decryption:
    // EndOfEarlyData was not received. The record bytes are irrelevant
    // because the guard fires before decryptProtected.
    var dummy: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.processClientFinished(&dummy),
    );
    try testing.expect(!server.isConnected());
}

// RFC 8446 §4.2.8 / RFC 10024 §4.1 — when a client sends multiple hybrid
// shares, the server chooses in its configured preference order.
test "preferredHybridShare follows server preference" {
    if (!capabilities.supportsHybridGroup(.server, .x25519_mlkem768) or
        !capabilities.supportsHybridGroup(.server, .secp256r1_mlkem768))
    {
        return error.SkipZigTest;
    }

    const preference = [_]NamedGroup{
        .secp256r1_mlkem768,
        .x25519_mlkem768,
    };
    var server: ServerHandshake = .init(
        .{ .hybrid_groups = &preference },
        try testConfig(try .generate()),
    );
    defer server.deinit();

    var x25519_share: [1216]u8 = undefined;
    var p256_share: [1249]u8 = undefined;
    const offered = [_]client_hello.ParsedKemKeyShare{
        .{ .group = .x25519_mlkem768, .data = &x25519_share },
        .{ .group = .secp256r1_mlkem768, .data = &p256_share },
    };
    const selected = server.core.preferredHybridShare(&offered);
    try testing.expect(selected != null);
    try testing.expectEqual(NamedGroup.secp256r1_mlkem768, selected.?.group);
}

/// Deferred server keypairs with fixed scalars (RFC 7748 §6.1 Alice for
/// X25519) so a derived ServerHello share is checkable.
fn deferredTestKeyPairs() KeyPairs {
    return .initDeferred(.init(test_x25519_seed), .init(test_p256_seed_b));
}

/// Each standardized hybrid group with the deferred public key its
/// classical component needs (RFC 10024 §4).
const HybridDerivation = struct { group: NamedGroup, derived: std.EnumSet(KeyPairs.Public) };
const hybrid_derivations = [_]HybridDerivation{
    .{ .group = .x25519_mlkem768, .derived = .init(.{ .x25519 = true }) },
    .{ .group = .secp256r1_mlkem768, .derived = .init(.{ .p256 = true }) },
    .{ .group = .secp384r1_mlkem1024, .derived = .init(.{ .p384 = true }) },
};

/// RFC 8446 §2 — drive a handshake from the ServerHello the server just
/// wrote to connected on both sides, then round-trip application data.
fn finishInMemoryHandshake(
    client: *ClientHandshake,
    server: *ServerHandshake,
    sh_record: []u8,
) !void {
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    _ = try client.handleRecord(sh_record, &client_out);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const flight_ev = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(server.isConnected());

    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
    const server_app = try server.sendApplicationData("pong", &server_out);
    var server_app_mut: [128]u8 = undefined;
    @memcpy(server_app_mut[0..server_app.len], server_app);
    const app_ev = try client.handleRecord(server_app_mut[0..server_app.len], &client_out);
    try testing.expectEqualStrings("pong", app_ev.application_data);
}

const HrrFirstFlight = enum { hybrid, standalone };

/// RFC 8446 §4.1.4, §4.2.8 — a first flight carrying a live KEM key share
/// survives HRR: the consumed key is retired only when ClientHello2 commits,
/// including after an undersized output rolls the retry back.
fn expectHrrKemHandshake(first_flight: HrrFirstFlight, short_retry: bool) !void {
    const hybrid_groups = [_]NamedGroup{.x25519_mlkem768};
    const kem_groups = [_]NamedGroup{.mlkem768};
    const expected_group: NamedGroup = switch (first_flight) {
        .hybrid => .mlkem768,
        .standalone => firstFlightGroupForTest(),
    };
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = switch (first_flight) {
            .hybrid => .{
                .supported_groups = &hybrid_groups,
                .initial_key_share = .x25519_mlkem768,
            },
            .standalone => .empty,
        },
        .kem_groups = &kem_groups,
        .key_share_groups = switch (first_flight) {
            .hybrid => &hybrid_groups,
            .standalone => &kem_groups,
        },
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch1_record = try client.start(&client_out);
    client.completeWrite();
    const ch1_header = try frame.parseHeader(ch1_record);
    const ch1 = try client_hello.parse(
        ch1_record[frame.header_len..][0..ch1_header.length()],
        .{},
    );
    switch (first_flight) {
        .hybrid => {
            try testing.expectEqual(@as(usize, 1), ch1.hybrid_key_shares.len);
            try testing.expectEqual(.x25519_mlkem768, ch1.hybrid_key_shares.get(0).group);
            try testing.expectEqual(@as(usize, 0), ch1.kem_key_shares.len);
        },
        .standalone => {
            try testing.expectEqual(@as(usize, 1), ch1.kem_key_shares.len);
            try testing.expectEqual(.mlkem768, ch1.kem_key_shares.get(0).group);
            try testing.expectEqual(@as(usize, 0), ch1.hybrid_key_shares.len);
        },
    }

    const server_kem_groups: []const NamedGroup = switch (first_flight) {
        .hybrid => &kem_groups,
        .standalone => &.{},
    };
    var server: ServerHandshake = .init(
        .{ .kem_groups = server_kem_groups },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const hrr_record = try server.acceptClientHello(ch1_record, &server_out);
    try testing.expectEqual(expected_group, try helloRetryGroupForTest(hrr_record));
    try testing.expectEqual(State.wait_ch, server.state());

    if (short_retry) {
        var hrr_attempt: [512]u8 = undefined;
        try testing.expect(hrr_record.len <= hrr_attempt.len);
        @memcpy(hrr_attempt[0..hrr_record.len], hrr_record);
        var short_out: [64]u8 = undefined;
        try testing.expectError(
            error.BufferTooShort,
            client.handleRecord(hrr_attempt[0..hrr_record.len], &short_out),
        );
        try testing.expectEqual(ClientHandshake.State.wait_sh, client.state());
        try testing.expectEqual(
            handshake_core.Client.State.wait_server_hello,
            client.core.state(),
        );
    }

    var hrr_retry: [512]u8 = undefined;
    try testing.expect(hrr_record.len <= hrr_retry.len);
    @memcpy(hrr_retry[0..hrr_record.len], hrr_record);
    const ch2_event = try client.handleRecord(hrr_retry[0..hrr_record.len], &client_out);
    const ch2_record = switch (ch2_event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expectEqual(expected_group, client.core.retryGroup().?);
    const ch2_header = try frame.parseHeader(ch2_record);
    const ch2 = try client_hello.parse(
        ch2_record[frame.header_len..][0..ch2_header.length()],
        .{},
    );
    switch (expected_group) {
        .mlkem768 => {
            try testing.expectEqual(@as(usize, 1), ch2.kem_key_shares.len);
            try testing.expectEqual(.mlkem768, ch2.kem_key_shares.get(0).group);
            try testing.expectEqual(@as(usize, 0), ch2.hybrid_key_shares.len);
        },
        .x25519 => {
            try testing.expect(ch2.public_key != null);
            try testing.expectEqual(@as(usize, 0), ch2.kem_key_shares.len);
            try testing.expectEqual(@as(usize, 0), ch2.hybrid_key_shares.len);
        },
        .secp256r1 => {
            try testing.expect(ch2.public_key_p256 != null);
            try testing.expectEqual(@as(usize, 0), ch2.kem_key_shares.len);
            try testing.expectEqual(@as(usize, 0), ch2.hybrid_key_shares.len);
        },
        else => unreachable,
    }

    const sh_record = try server.acceptClientHello(ch2_record, &server_out);
    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    try testing.expectEqual(expected_group, client.negotiatedGroup().?);
    try testing.expectEqual(expected_group, server.negotiatedGroup().?);
}

// RFC 8446 §4.1.4, §4.2.8, RFC 10024 §4.1 — an HRR after a first flight
// carrying a live X25519MLKEM768 share completes (or retries after a
// BufferTooShort rollback), retiring the first-flight hybrid key only when
// ClientHello2 commits.
test "hybrid first-flight HRR retires KEM keys and completes" {
    if (!capabilities.supportsHybridGroup(.client, .x25519_mlkem768) or
        !capabilities.supportsHybridGroup(.server, .x25519_mlkem768) or
        !capabilities.supportsKemGroup(.client, .mlkem768) or
        !capabilities.supportsKemGroup(.server, .mlkem768))
    {
        return error.SkipZigTest;
    }
    try expectHrrKemHandshake(.hybrid, false);
    try expectHrrKemHandshake(.hybrid, true);
}

// RFC 8446 §4.1.4, §4.2.8, draft-ietf-tls-mlkem §4 — an HRR after a first
// flight carrying a live standalone ML-KEM-768 share completes (or retries
// after a BufferTooShort rollback), retiring the standalone key at commit.
test "standalone first-flight HRR retires KEM keys and completes" {
    if (!capabilities.supportsKemGroup(.client, .mlkem768) or
        !capabilities.supportsKemGroup(.server, .mlkem768))
        return error.SkipZigTest;
    try expectHrrKemHandshake(.standalone, false);
    try expectHrrKemHandshake(.standalone, true);
}

// RFC 10024 §2 — neither side configures anything here: the shipped client
// policy shares X25519MLKEM768 and the shipped server policy answers it, so a
// default handshake reaches application data over the hybrid group.
test "default policies negotiate X25519MLKEM768 end to end" {
    if (!capabilities.supportsHybridGroup(.client, .x25519_mlkem768) or
        !capabilities.supportsHybridGroup(.server, .x25519_mlkem768))
        return error.SkipZigTest;

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(.x25519_mlkem768, server.negotiatedGroup().?);

    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);

    // Both roles still report the group once connected, and the server keeps
    // it across extraction so a pooled caller can report it later.
    try testing.expectEqual(.x25519_mlkem768, client.negotiatedGroup().?);
    try testing.expectEqual(.x25519_mlkem768, server.negotiatedGroup().?);
    var established = server.extractEstablished();
    defer established.deinit();
    try testing.expectEqual(.x25519_mlkem768, established.negotiatedGroup());
}

// RFC 8446 §4.2.8 — a server without hybrid policy selects the classical
// share, and the client can see that it happened. This is the check an
// application uses to refuse a downgraded connection.
test "client reports a classical group when the server declines the hybrid" {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();
    try testing.expect(client.negotiatedGroup() == null);

    var server: ServerHandshake = .init(
        .{ .hybrid_groups = &.{} },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    // The first-flight classical group: X25519 normally, P-256 in an
    // approved-only build that does not advertise X25519.
    const classical = firstFlightGroupForTest();
    try testing.expectEqual(classical, server.negotiatedGroup().?);

    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    try testing.expectEqual(classical, client.negotiatedGroup().?);
}

// RFC 10024 §2, RFC 8446 §6.2 — a client whose policy rejects classical
// fallback aborts before key derivation when the server answers with a
// classical group, and the failure maps to handshake_failure for the peer.
test "client strict hybrid policy rejects a classical ServerHello" {
    if (!capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{
            .supported_groups = &.{.x25519_mlkem768},
            .initial_key_share = .x25519_mlkem768,
            .classical_fallback = .reject,
        },
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{ .hybrid_groups = &.{} },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);

    try testing.expectError(
        error.ClassicalKeyExchangeRejected,
        client.processServerHello(sh_record[frame.header_len..]),
    );
    try testing.expectEqual(
        .handshake_failure,
        alert.alertForError(error.ClassicalKeyExchangeRejected).?,
    );
}

// RFC 8446 §4.2.8, §7.4.2 — the server derives only the classical group the
// client selected, and the handshake reaches application data on it.
test "in-memory classical handshake on deferred keypairs reaches app data" {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        // This test is about the deferred classical keypair, so it pins a
        // classical first flight instead of the post-quantum default.
        .hybrid = .empty,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = deferredTestKeyPairs(),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    const first_group = firstFlightGroupForTest();
    try testing.expectEqual(first_group, server.core.negotiatedGroup().?);
    try testing.expect(server.core.keypairs == null);
    const sh_header = try frame.parseHeader(server_out[0..sh_record.len]);
    const sh = try server_hello.parse(
        server_out[frame.header_len..][0..sh_header.length()],
    );
    if (first_group == .x25519) {
        try testing.expectEqualSlices(u8, &test_x25519_public, sh.key_share.x25519);
    } else {
        const expected = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_b));
        try testing.expectEqualSlices(u8, &expected.public_key.data, sh.key_share.secp256r1);
    }

    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    try testing.expect(server.core.keypairs == null);
}

// draft-ietf-tls-mlkem §4.1 — server standalone KEM policy accepts only
// unique, supported standalone codepoints and can be the sole group family.
test "ServerConfig.validate checks standalone KEM groups" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var config: ServerConfig = .{ .kem_groups = &.{.x25519_mlkem768} };
    try testing.expectError(error.InvalidKemPolicy, config.validate(&keypairs));
    config.kem_groups = &.{.secp256r1};
    try testing.expectError(error.InvalidKemPolicy, config.validate(&keypairs));
    config.kem_groups = &.{ .mlkem768, .mlkem768 };
    try testing.expectError(error.InvalidKemPolicy, config.validate(&keypairs));
    if (!backend.supportsParameterSet(.mlkem1024)) {
        config.kem_groups = &.{.mlkem1024};
        try testing.expectError(error.KemGroupUnavailable, config.validate(&keypairs));
    }
    if (capabilities.supportsKemGroup(.server, .mlkem768)) {
        config = .{
            .kem_groups = &.{.mlkem768},
            .hybrid_groups = &.{},
            .classical_groups = &.{},
        };
        try config.validate(&keypairs);
    }
}

fn expectStandaloneKemHandshake(group: NamedGroup) !void {
    if (!capabilities.supportsKemGroup(.client, group) or
        !capabilities.supportsKemGroup(.server, group)) return error.SkipZigTest;
    const enabled_groups = [_]NamedGroup{group};
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .kem_groups = &enabled_groups,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();
    const ch_header = try frame.parseHeader(ch_record);
    const ch = try client_hello.parse(ch_record[frame.header_len..][0..ch_header.length()], .{});
    try testing.expectEqual(@as(usize, 1), ch.kem_key_shares.len);
    try testing.expectEqual(group, ch.kem_key_shares.get(0).group);
    try testing.expectEqual(
        @as(usize, group.publicKeyLen().?),
        ch.kem_key_shares.get(0).data.len,
    );

    var server: ServerHandshake = .init(
        .{ .kem_groups = &enabled_groups },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    const sh_header = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..sh_header.length()]);
    try testing.expectEqual(group, sh.key_share.group());
    try testing.expectEqual(
        @as(usize, group.serverKeyShareLen().?),
        sh.key_share.kem.data.len,
    );
    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    try testing.expectEqual(group, client.negotiatedGroup().?);
    try testing.expectEqual(group, server.negotiatedGroup().?);
}

// draft-ietf-tls-mlkem §4.1-§4.2 — ML-KEM-768 carries a 1184-byte client
// encapsulation key and 1088-byte server ciphertext, and beats every hybrid.
test "in-memory ML-KEM-768 standalone handshake reaches app data" {
    try expectStandaloneKemHandshake(.mlkem768);
}

// draft-ietf-tls-mlkem §4.1-§4.2 — ML-KEM-1024 carries 1568-byte shares and
// completes where the backend supplies that parameter set.
test "in-memory ML-KEM-1024 standalone handshake reaches app data" {
    try expectStandaloneKemHandshake(.mlkem1024);
}

// RFC 8446 §4.1.4, §4.2.8 and draft-ietf-tls-mlkem §4.1 — an advertised but
// unshared ML-KEM-1024 group is obtained through HRR and keyed in ClientHello2.
test "standalone ML-KEM-1024 negotiates through HRR" {
    const group: NamedGroup = .mlkem1024;
    if (!capabilities.supportsKemGroup(.client, group) or
        !capabilities.supportsKemGroup(.server, group)) return error.SkipZigTest;
    const enabled_groups = [_]NamedGroup{group};
    const classical_share = [_]NamedGroup{.secp256r1};
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
        .kem_groups = &enabled_groups,
        .key_share_groups = &classical_share,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch1_record = try client.start(&client_out);
    client.completeWrite();
    const ch1_header = try frame.parseHeader(ch1_record);
    const ch1 = try client_hello.parse(ch1_record[frame.header_len..][0..ch1_header.length()], .{});
    try testing.expect(ch1.groups.contains(group));
    try testing.expectEqual(@as(usize, 0), ch1.kem_key_shares.len);

    var server: ServerHandshake = .init(.{
        .kem_groups = &enabled_groups,
        .hybrid_groups = &.{},
        .classical_groups = &classical_share,
    }, try testConfig(try .generate()));
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const hrr_record = try server.acceptClientHello(ch1_record, &server_out);
    const hrr_header = try frame.parseHeader(hrr_record);
    const hrr = try server_hello.parseHelloRetryRequest(
        hrr_record[frame.header_len..][0..hrr_header.length()],
    );
    try testing.expectEqual(group, hrr.selected_group.?);

    var hrr_rx: [4096]u8 = undefined;
    @memcpy(hrr_rx[0..hrr_record.len], hrr_record);
    const ch2_event = try client.handleRecord(hrr_rx[0..hrr_record.len], &client_out);
    const ch2_record = switch (ch2_event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    const ch2_header = try frame.parseHeader(ch2_record);
    const ch2 = try client_hello.parse(ch2_record[frame.header_len..][0..ch2_header.length()], .{});
    try testing.expectEqual(@as(usize, 1), ch2.kem_key_shares.len);
    try testing.expectEqual(group, ch2.kem_key_shares.get(0).group);
    try testing.expectEqual(@as(usize, 1568), ch2.kem_key_shares.get(0).data.len);

    const sh_record = try server.acceptClientHello(ch2_record, &server_out);
    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    try testing.expectEqual(group, client.negotiatedGroup().?);
    try testing.expectEqual(group, server.negotiatedGroup().?);
}

// draft-ietf-tls-mlkem §4.1 — an empty standalone list is opt-out, so the
// shipped hybrid or classical first flight and server selection stay unchanged.
test "empty standalone KEM policy preserves the shipped default" {
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();
    var server: ServerHandshake = .init(
        .{ .kem_groups = &.{} },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    const expected = if (capabilities.supportsHybridGroup(.server, .x25519_mlkem768))
        NamedGroup.x25519_mlkem768
    else
        firstFlightGroupForTest();
    try testing.expectEqual(expected, server.negotiatedGroup().?);
    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    try testing.expectEqual(expected, client.negotiatedGroup().?);
}

// RFC 10024 §4 — every standardized hybrid group completes an in-memory
// authenticated handshake and protects application data with the composed
// ECDHE + ML-KEM shared secret. The server's classical keys start deferred:
// encapsulation derives exactly the one the group uses.
test "in-memory RFC 10024 hybrid group matrix reaches app data" {
    var tested = false;

    for (hybrid_derivations) |case| {
        const group = case.group;
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;

        const enabled_groups = [_]NamedGroup{group};
        var client_keys: KeyPairs = try .init(try .generate());
        if (group == .secp384r1_mlkem1024) client_keys.useP384(try .generate());
        var client: ClientHandshake = .init(.{
            .leaf_key_storage = &test_client_leaf_key_storage,
            .keypairs = client_keys,
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .hybrid = .{
                .supported_groups = &enabled_groups,
                .initial_key_share = group,
            },
        });
        client.core.policy.insecure_no_chain_anchor = true;
        defer client.deinit();

        var client_out: [4096]u8 = undefined;
        const ch_record = try client.start(&client_out);
        client.completeWrite();

        // Every case configures a P-384 secret, so the derived set proves two
        // things at once: the selected group's component is derived, and the
        // P-384 component is not derived for a group that does not use it
        // (#247). Swap in `deferredTestKeyPairs()` here and the P-384
        // assertion below goes vacuous.
        const config: Config = .{
            .keypairs = .initDeferredWithP384(
                .init(test_x25519_seed),
                .init(test_p256_seed_b),
                .init(test_p384_seed_a),
            ),
            .random = .zero,
        };
        var server: ServerHandshake = .init(.{ .hybrid_groups = &enabled_groups }, config);
        defer server.deinit();

        var server_out: [4096]u8 = undefined;
        const sh_record = try server.acceptClientHello(ch_record, &server_out);
        try testing.expectEqual(group, server.core.negotiatedGroup().?);
        try testing.expect(server.core.keypairs == null);

        try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    }

    if (!tested) return error.SkipZigTest;
}

/// Complete an authenticated in-memory handshake with both roles configured
/// for `group` alone, so nothing else can be negotiated: the client offers
/// only that PQ group and refuses a classical answer, and the server accepts
/// only that PQ group and no classical one. Never skips; an unsupported group
/// is an error.
fn negotiatePqGroup(group: NamedGroup) !void {
    errdefer print("advertised PQ group failed to negotiate: {s}\n", .{@tagName(group)});
    const enabled_groups = [_]NamedGroup{group};
    const is_hybrid = group.hybridSpec() != null;
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    if (capabilities.requiresP384(&enabled_groups)) client_keys.useP384(try .generate());
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = client_keys,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = if (is_hybrid) .{
            .supported_groups = &enabled_groups,
            .initial_key_share = group,
            .classical_fallback = .reject,
        } else .empty,
        .kem_groups = if (is_hybrid) &.{} else &enabled_groups,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{
        .kem_groups = if (is_hybrid) &.{} else &enabled_groups,
        .hybrid_groups = if (is_hybrid) &enabled_groups else &.{},
        .classical_groups = &.{},
    }, try testConfigWithP384());
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(group, server.negotiatedGroup().?);
    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    try testing.expectEqual(group, client.negotiatedGroup().?);
    try testing.expectEqual(group, server.negotiatedGroup().?);
}

// RFC 10024 §4, draft-ietf-tls-mlkem §4 — every post-quantum group the
// capability row advertises completes a handshake against the linked provider.
// The row is build policy; this test is the evidence that the provider can
// answer it. The only group not tried is one the build does not advertise, and
// the count check keeps a skipped group from passing as an untried one.
test "every advertised PQ group negotiates against the linked provider" {
    var negotiated: usize = 0;
    var advertised: usize = 0;
    for (capabilities.current.server_groups) |group| {
        if (group.hybridSpec() == null and group.kemParameterSet() == null) continue;
        advertised += 1;
        try negotiatePqGroup(group);
        negotiated += 1;
    }
    try testing.expect(advertised > 0);
    try testing.expectEqual(advertised, negotiated);
}

// RFC 8446 §4.1.4, RFC 10024 §4.1 — advertising a hybrid group without an
// initial share lets the server select it through HRR; ClientHello2 then
// carries exactly that group's full hybrid share. ClientHello1 carries real
// X25519 and P-256 shares the server passes over, so HRR derives nothing and
// ClientHello2 derives only the hybrid's classical key.
test "RFC 10024 hybrid group matrix negotiates through HRR" {
    var tested = false;

    for (hybrid_derivations) |case| {
        const group = case.group;
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;

        const enabled_groups = [_]NamedGroup{group};
        var client_keys: KeyPairs = try .init(try .generate());
        if (group == .secp384r1_mlkem1024) client_keys.useP384(try .generate());
        var client: ClientHandshake = .init(.{
            .leaf_key_storage = &test_client_leaf_key_storage,
            .keypairs = client_keys,
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .hybrid = .{
                .supported_groups = &enabled_groups,
                .initial_key_share = null,
            },
        });
        defer client.deinit();

        var client_out: [4096]u8 = undefined;
        const ch1_record = try client.start(&client_out);
        client.completeWrite();
        const ch1_header = try frame.parseHeader(ch1_record);
        const ch1_body = ch1_record[frame.header_len..][0..ch1_header.length()];
        const ch1 = try client_hello.parse(ch1_body, .{});
        try testing.expect(ch1.public_key != null and ch1.public_key_p256 != null);

        // Every case configures a P-384 secret, so the derived set proves two
        // things at once: the selected group's component is derived, and the
        // P-384 component is not derived for a group that does not use it
        // (#247). Swap in `deferredTestKeyPairs()` here and the P-384
        // assertion below goes vacuous.
        const config: Config = .{
            .keypairs = .initDeferredWithP384(
                .init(test_x25519_seed),
                .init(test_p256_seed_b),
                .init(test_p384_seed_a),
            ),
            .random = .zero,
        };
        var server: ServerHandshake = .init(.{ .hybrid_groups = &enabled_groups }, config);
        defer server.deinit();

        var server_out: [4096]u8 = undefined;
        const hrr_record = try server.acceptClientHello(ch1_record, &server_out);
        const hrr_header = try frame.parseHeader(hrr_record);
        const hrr = try server_hello.parseHelloRetryRequest(
            hrr_record[frame.header_len..][0..hrr_header.length()],
        );
        try testing.expectEqual(group, hrr.selected_group.?);
        try testing.expect(server.core.keypairs.?.derived.eql(.empty));

        var hrr_rx: [4096]u8 = undefined;
        @memcpy(hrr_rx[0..hrr_record.len], hrr_record);
        const ch2_event = try client.handleRecord(hrr_rx[0..hrr_record.len], &client_out);
        const ch2_record = switch (ch2_event) {
            .write => |record| record,
            else => return error.UnexpectedEvent,
        };
        client.completeWrite();

        const ch2_header = try frame.parseHeader(ch2_record);
        const ch2 = try client_hello.parse(
            ch2_record[frame.header_len..][0..ch2_header.length()],
            .{},
        );
        try testing.expectEqual(group, ch2.hybrid_key_shares.get(0).group);
        try testing.expect(ch2.public_key == null);
        try testing.expect(ch2.public_key_p256 == null);
        try testing.expect(ch2.public_key_p384 == null);

        const sh_record = try server.acceptClientHello(ch2_record, &server_out);
        try testing.expectEqual(group, server.core.negotiatedGroup().?);
        try testing.expect(server.core.keypairs == null);
        _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
        try testing.expectEqual(group, client.core.retryGroup().?);
    }

    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.2.7, RFC 10024 §4 — the default server policy answers a hybrid
// share, and only a server that sets `hybrid_groups = &.{}` ignores it and
// falls back to an offered classical share.
test "hybrid share follows server policy" {
    if (!capabilities.supportsHybridGroup(.client, .secp256r1_mlkem768))
        return error.SkipZigTest;

    var client_keys: KeyPairs = .initWithP256(
        try .generate(),
        try .generateDeterministic(.init(test_p256_seed_a)),
    );
    defer client_keys.secureZero();
    var hybrid_key: hybrid_kex.ClientKeyPair = try .generate(.secp256r1_mlkem768);
    defer hybrid_key.deinit();
    var hybrid_public: [hybrid_kex.max_client_share_len]u8 = undefined;
    const public_key = try hybrid_key.publicKey(&client_keys, &hybrid_public);
    const share: client_hello.KemShare = .{
        .group = .secp256r1_mlkem768,
        .data = public_key,
    };
    var ch_buf: [4096]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_keys.x25519.public_key,
        .public_key_p256 = client_keys.p256.public_key,
        .public_key_p384 = null,
        .server_name = null,
        .alpn_protocols = &.{},
        .hybrid_groups = &.{share.group},
        .hybrid_share = share,
    });
    var ch_record: [4096]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var default_server: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer default_server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try default_server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &server_out,
    );
    try testing.expectEqual(.secp256r1_mlkem768, default_server.core.negotiatedGroup().?);

    var classical: ServerHandshake = .init(
        .{ .hybrid_groups = &.{} },
        try testConfig(try .generate()),
    );
    defer classical.deinit();
    _ = try classical.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &server_out,
    );
    try testing.expectEqual(NamedGroup.x25519, classical.core.negotiatedGroup().?);
}

// RFC 8446 §4.1.4 — full HelloRetryRequest round trip in memory: the client
// advertises secp256r1 in supported_groups but sends only an X25519 key_share,
// the server emits an HRR selecting secp256r1, the client sends ClientHello2
// with a secp256r1 key_share, and the handshake completes to connected with a
// working application-data round trip. Exercises both state machines and the
// §4.4.1 transcript collapse end-to-end.
test "in-memory HRR round trip reaches app data" {
    const client_keypair: x25519.KeyPair = try .generate();

    var client_keypairs: KeyPairs = try .init(client_keypair);
    client_keypairs.p256 = try .generateDeterministic(.init(@splat(0x53)));
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = client_keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        // ClientHello1 is injected below and carries no hybrid group, and
        // RFC 8446 §4.1.2 requires ClientHello2 to repeat it.
        .hybrid = .empty,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;

    // ClientHello1: advertise x25519 + secp256r1 in supported_groups but send
    // a GREASE key_share (patch the X25519 key_share group to 0x6a6a) so the
    // server has no matching key_share and must HRR. The client still has its
    // real x25519/p256 keypairs for ClientHello2.
    var ch1_buf: [512]u8 = undefined;
    const first_group = firstFlightGroupForTest();
    const ch1 = (try client_hello.encodeRetry(&ch1_buf, .{
        .random = .zero,
        .x25519_public_key = client.core.keypairs.?.x25519.public_key,
        .p256_public_key = client.core.keypairs.?.p256.public_key,
        .p384_public_key = null,
        .selected_group = first_group,
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    patchClientHelloKeyShareGroup(@constCast(ch1), 0x6a6a);
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);
    injectClientHelloForTest(&client, ch1);
    client.pending_write.mark();
    client.completeWrite();

    // Deferred keys: HRR names a group without deriving anything, and
    // ClientHello2 derives the X25519 key alone (#136).
    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = deferredTestKeyPairs(),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const hrr_record = try server.acceptClientHello(
        ch1_record[0 .. frame.header_len + ch1.len],
        &server_out,
    );
    // The server must have emitted an HRR selecting a supported group (x25519,
    // the first in the client's supported_groups that the server supports).
    const hrr_hdr = try frame.parseHeader(hrr_record);
    const hrr = try server_hello.parseHelloRetryRequest(
        hrr_record[frame.header_len..][0..hrr_hdr.length()],
    );
    try testing.expectEqual(first_group, hrr.selected_group.?);
    try testing.expectEqual(.wait_ch, server.state());
    try testing.expect(server.core.keypairs.?.derived.eql(.empty));

    // Client consumes the HRR and emits ClientHello2 as a framed .write event.
    var client_out: [1024]u8 = undefined;
    var hrr_rx: [128]u8 = undefined;
    @memcpy(hrr_rx[0..hrr_record.len], hrr_record);
    const ch2_event = try client.handleRecord(hrr_rx[0..hrr_record.len], &client_out);
    const ch2_msg = switch (ch2_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.core.retryGroup() != null);
    try testing.expectEqual(hrr.selected_group.?, client.core.retryGroup().?);

    var ch2_record: [1024]u8 = undefined;
    @memcpy(ch2_record[0..ch2_msg.len], ch2_msg);
    const ch2_header = try frame.parseHeader(ch2_record[0..ch2_msg.len]);
    try testing.expectEqual(frame.ContentType.handshake, ch2_header.content_type);
    try testing.expectEqual(ch2_msg.len - frame.header_len, ch2_header.length());

    // Server accepts ClientHello2 and emits ServerHello.
    const sh_record = try server.acceptClientHello(ch2_record[0..ch2_msg.len], &server_out);
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expect(server.core.keypairs == null);
    // Client processes the real ServerHello (post-HRR).
    try client.processServerHello(sh_record[frame.header_len..]);

    // Server sends the authenticated flight.
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const flight_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (flight_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expect(server.isConnected());

    // Application-data round trip under the post-HRR keys.
    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );

    const server_app = try server.sendApplicationData("pong", &server_out);
    var server_app_mut: [128]u8 = undefined;
    @memcpy(server_app_mut[0..server_app.len], server_app);
    const ev = try client.handleRecord(server_app_mut[0..server_app.len], &client_out);
    try testing.expectEqualStrings("pong", ev.application_data);
}

test "acceptClientHello: server suite preference" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    const suites = [_]CipherSuite{.aes_256_gcm_sha384};
    hs.supported_suites = &suites;
    var out: [2048]u8 = undefined;
    const sh_record = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    const hdr = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqual(.aes_256_gcm_sha384, sh.cipher_suite);
}

// RFC 6066 §3 — server_name extension: server must be able to read the
// requested hostname to select the appropriate certificate.
test "acceptClientHello: exposes SNI via clientServerName" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{},
    );
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    _ = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    try testing.expectEqualStrings("example.com", hs.clientServerName().?);
}

// RFC 6066 §3 — SNI is optional; no server_name extension means null.
test "acceptClientHello: clientServerName is null when SNI absent" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    _ = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    try testing.expectEqual(null, hs.clientServerName());
}

test "acceptClientHello: rejects unsupported suite" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    patchClientHelloCipherSuites(ch, null);
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    try testing.expectError(
        error.UnsupportedCipherSuite,
        hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out),
    );
}

// RFC 8446 §4.1.2, §9.3 — servers ignore unknown cipher-suite code points and
// negotiate a recognized alternative from the same ClientHello vector.
test "acceptClientHello: ignores unknown cipher suites in mixed list" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    // Unknown code points surround one recognized alternative.
    patchClientHelloCipherSuites(ch, .aes_256_gcm_sha384);

    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    const sh_record = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    const sh_hdr = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..sh_hdr.length()]);
    try testing.expectEqual(.aes_256_gcm_sha384, sh.cipher_suite);
}

// RFC 8446 §2 — the server must not emit an ephemeral share for a group not
// offered by the client.
test "acceptClientHello: rejects ClientHello with no shared group" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const first_group = @backingInt(firstFlightGroupForTest());
    var i: usize = 0;
    while (i + 1 < ch.len) : (i += 1) {
        if (memx.readInt(u16, ch_buf[i..][0..2]) == first_group) {
            ch_buf[i..][0..2].* = .{ 0x6a, 0x6a };
        }
    }

    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    try testing.expectError(
        error.UnsupportedKeyShare,
        hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out),
    );
}

// RFC 8446 §5.1 — server reassembles a ClientHello whose handshake body is
// split across two TLS records and responds with a ServerHello.
test "handleRecord: reassembles ClientHello split across records" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});

    // Split the handshake message body after the 4-byte header.
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);
    try testing.expectEqual(.wait_ch, hs.state());

    const remaining = ch_msg.len - split_at;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch_msg[split_at..]);

    const ev2 = try hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out);
    try testing.expectEqual(.wait_client_finished, hs.state());
    const sh_hdr = try frame.parseHeader(ev2.write);
    try testing.expectEqual(frame.ContentType.handshake, sh_hdr.content_type);
}

// RFC 8446 §5.1 — server reassembles a ClientHello whose 4-byte handshake
// header is in one record and the entire body is in a second record.
test "handleRecord: reassembles ClientHello with header and body in separate records" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});

    // Split immediately after the 4-byte handshake header.
    const split_at: usize = handshake_header_len;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);

    const remaining = ch_msg.len - split_at;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch_msg[split_at..]);

    const ev2 = try hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out);
    try testing.expectEqual(.wait_client_finished, hs.state());
    _ = ev2.write;
}

// RFC 8446 §5.1 — a ChangeCipherSpec record arriving while a ClientHello
// fragment is pending is illegal (short of any valid CCS compatibility window).
test "handleRecord: rejects CCS while ClientHello fragment pending" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);

    // CCS is illegal mid-fragment regardless of HRR state.
    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §5.1 — an alert record while a ClientHello fragment is pending
// terminates the connection; the partial ClientHello is discarded.
test "handleRecord: processes alert while ClientHello fragment pending" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);

    // A fatal alert terminates the connection mid-fragment.
    var alert_rec = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&alert_rec, &out));
    // RFC 8446 §6.2 — the peer's exact level/description is retained (#85).
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §6 — a plaintext fatal alert before the ClientHello aborts and
// records the peer's exact level/description; reinitialization starts null (#85).
test "handleRecord: plaintext fatal alert in wait_ch records detail" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [64]u8 = undefined;
    try testing.expect(hs.lastPeerAlert() == null);

    var alert_rec = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x0a };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&alert_rec, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        hs.lastPeerAlert(),
    );

    // Deinit + reinitialization of the same engine starts null (#85).
    hs.deinit();
    hs = .init(.{}, try testConfig(try .generate()));
    try testing.expect(hs.lastPeerAlert() == null);
}

// RFC 8446 §6 — AlertLevel and AlertDescription are non-exhaustive; unknown
// codes are legal on the wire and must be preserved verbatim for diagnostics.
test "handleRecord: unknown alert codes are preserved" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [64]u8 = undefined;

    var unknown = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x05, 0xee };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&unknown, &out));
    try testing.expect(hs.lastPeerAlert() != null);
    const got = hs.lastPeerAlert().?;
    try testing.expectEqual(@as(u8, 5), @backingInt(got.level));
    try testing.expectEqual(@as(u8, 0xee), @backingInt(got.description));
}

// RFC 8446 §6 — a later non-close_notify alert replaces an earlier one;
// close_notify (§6.1) and malformed records leave the stored detail unchanged.
test "handleRecord: lastPeerAlert replaced by later alert, preserved by close/malformed" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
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
    try testing.expectEqual(Event.closed, try hs.handleRecord(&close, &out));
    var bad = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x03, 0x02, 0x28, 0x00 };
    try testing.expectError(error.InvalidAlertLength, hs.handleRecord(&bad, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .warning, .description = .user_canceled }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §5.1 — a fragmented ClientHello without a caller-provided
// reassembly buffer is rejected with IncompleteRecord (maps to decode_error).
test "handleRecord: rejects fragmented ClientHello without reassembly buffer" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});

    // Split after the 4-byte handshake header so the record is shorter
    // than the handshake message.
    const split_at: usize = handshake_header_len;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    // No useHandshakeBuffer call — fragmentation must be rejected.
    try testing.expectError(
        error.IncompleteRecord,
        hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out),
    );
}

// RFC 8446 §5.1 — a reassembled ClientHello whose content fails parsing resets
// reassembly state and zeroes the buffered bytes so the caller can retry with
// a fresh ClientHello.
test "handleRecord: state reset after invalid fragmented ClientHello" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});

    // Split halfway through the body.
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer hs.deinit();
    var reassembly: [1024]u8 = @splat(0xc7);
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;
    _ = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);

    // Fill the rest with nonzero garbage — assembles into an invalid CH, and
    // every byte the completing record wrote must be wiped on rollback.
    const remaining = ch_msg.len - split_at;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memset(rec2[frame.header_len..][0..remaining], 0x01);

    // A parse error is expected; state must be reset regardless of which
    // malformed-extension check catches the garbage tail first.
    if (hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out)) |_| {
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.DuplicateExtension, error.InvalidExtensionLength => {},
        else => return err,
    }
    // Rollback wipes the whole assembled message, including the completing
    // fragment this record carried, and nothing past it.
    try testing.expect(mem.allEqual(u8, reassembly[0..ch_msg.len], 0));
    try testing.expect(mem.allEqual(u8, reassembly[ch_msg.len..], 0xc7));

    // State reset verified: a fresh complete ClientHello should succeed.
    var record: [1024]u8 = undefined;
    const record_hdr: frame.Header = .init(.handshake, @intCast(ch_msg.len));
    record_hdr.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch_msg.len], ch_msg);
    _ = try hs.handleRecord(record[0 .. frame.header_len + ch_msg.len], &out);
}

// RFC 8446 §5.1 — extra handshake bytes after the completed fragmented
// ClientHello are not part of the ClientHello and must not be silently dropped.
test "handleRecord: rejects trailing bytes after fragmented ClientHello" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;
    _ = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);

    const remaining = ch_msg.len - split_at;
    const trailing = [_]u8{ @backingInt(HandshakeType.finished), 0, 0, 0 };
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining + trailing.len));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch_msg[split_at..]);
    @memcpy(rec2[frame.header_len + remaining ..][0..trailing.len], &trailing);

    try testing.expectError(
        error.UnexpectedMessage,
        hs.handleRecord(rec2[0 .. frame.header_len + remaining + trailing.len], &out),
    );

    var record: [1024]u8 = undefined;
    const record_hdr: frame.Header = .init(.handshake, @intCast(ch_msg.len));
    record_hdr.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch_msg.len], ch_msg);
    _ = try hs.handleRecord(record[0 .. frame.header_len + ch_msg.len], &out);
}

// RFC 8446 §5.1 — after HelloRetryRequest, a ClientHello2 split across
// multiple records is reassembled and processed.
test "handleRecord: reassembles ClientHello2 split across records after HRR" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    // CH1 with a non-X25519 key share triggers HRR.
    var ch1_buf: [512]u8 = undefined;
    const ch1 = try encodeClientHelloForTest(&ch1_buf, client_keypair.public_key, null, &.{});
    var hrr_ch1_buf: [512]u8 = undefined;
    const hrr_ch1 = clientHelloWithKeyShareGroup(
        &hrr_ch1_buf,
        ch1,
        0x6a6a,
    );
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(hrr_ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..hrr_ch1.len], hrr_ch1);

    var hs: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;
    _ = try hs.acceptClientHello(
        ch1_record[0 .. frame.header_len + hrr_ch1.len],
        &out,
    );
    try testing.expectEqual(.wait_ch, hs.state());

    // Dummy CCS after HRR.
    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectEqual(Event.none, try hs.handleRecord(&ccs, &out));

    // CH2 with X25519 key share, split across records.
    var ch2_buf: [512]u8 = undefined;
    const ch2 = try encodeClientHelloForTest(&ch2_buf, client_keypair.public_key, null, &.{});
    const split_at = handshake_header_len + (ch2.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch2[0..split_at]);

    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);

    const remaining = ch2.len - split_at;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch2[split_at..]);

    const ev2 = try hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out);
    try testing.expectEqual(.wait_client_finished, hs.state());
    _ = ev2.write;
}

// RFC 8446 §5.1 — a client Finished handshake message fragmented across two
// encrypted records is reassembled and verified.
test "handleRecord: reassembles fragmented client Finished across encrypted records" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    // Encode the client Finished handshake message.
    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| blk: {
            var client_finished_key = s.clientFinishedKey();
            defer client_finished_key.secureZero();
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };

    // Split the Finished after the 4-byte handshake header.
    // Record 1: handshake header (type + 3-byte length).
    // Record 2: verify_data body.
    const split_at: usize = handshake_header_len;

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var wire1: [128]u8 = undefined;
    const rec1 = try client_tx.encrypt(.handshake, fin[0..split_at], &wire1);
    var wire2: [128]u8 = undefined;
    const rec2 = try client_tx.encrypt(.handshake, fin[split_at..], &wire2);

    var out: [64]u8 = undefined;
    const ev1 = try server.handleRecord(wire1[0..rec1.len], &out);
    try testing.expectEqual(Event.none, ev1);
    try testing.expectEqual(.wait_client_finished, server.state());

    const ev2 = try server.handleRecord(wire2[0..rec2.len], &out);
    try testing.expectEqual(Event.none, ev2);
    try testing.expectEqual(.connected, server.state());
    // No reassembly storage was supplied, so the small inline fallback carried
    // the fragment and cleared it on completion.
    try testing.expectEqual(@as(usize, 0), server.fin_fallback.len);
    try testing.expect(mem.allEqual(u8, server.fin_fallback.buffer[0..fin.len], 0));
}

const FragmentedClientAuthFlight = enum { complete, bad_finished, pending_deinit };

fn captureClientAuthFlight(
    client: *ClientHandshake,
    server: *ServerHandshake,
    client_out: *[4096]u8,
    server_out: *[4096]u8,
    flight: *[4096]u8,
) !usize {
    const ch_record = try client.start(client_out);
    client.completeWrite();
    const sh_record = try server.acceptClientHello(ch_record, server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var unused: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &unused,
        server_out,
    );
    const event = try client.handleRecord(server_out[0..flight_record.len], client_out);
    const client_flight_record = switch (event) {
        .write => |write| write,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    var inspect_rx = try peer_layer.fromServerRx(server);
    defer inspect_rx.deinit();
    var inspect_buf: [4096]u8 = undefined;
    @memcpy(inspect_buf[0..client_flight_record.len], client_flight_record);
    const decrypted = try inspect_rx.decrypt(inspect_buf[0..client_flight_record.len]);
    try testing.expect(decrypted.content.len <= flight.len);
    @memcpy(flight[0..decrypted.content.len], decrypted.content);
    return decrypted.content.len;
}

// RFC 8446 §4.4.2, §4.4.3, §4.4.4, §5.1 — the client Certificate,
// CertificateVerify, and Finished flight fragments across encrypted records
// into the caller's reassembly storage; completion, verification failure, and
// deinit all zero the bytes it held.
fn expectFragmentedClientAuthFlight(scenario: FragmentedClientAuthFlight) !void {
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    client.core.credentials = try .init(
        .init(&.{clientEcdsaCertDer()}),
        client_signer.signer(),
    );

    var reassembly: [ch_reassembly_buffer_size]u8 = @splat(0xc7);
    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .reassembly = &reassembly,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    var server_deinited = false;
    defer if (!server_deinited) server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var flight: [4096]u8 = undefined;
    const flight_len = try captureClientAuthFlight(
        &client,
        &server,
        &client_out,
        &server_out,
        &flight,
    );
    try testing.expect(flight_len > 64);
    if (scenario == .bad_finished) flight[flight_len - 1] ^= 0xff;
    const split_at: usize = 20;

    var peer_tx = try peer_layer.fromServerRx(&server);
    defer peer_tx.deinit();
    var wire_one: [4096]u8 = undefined;
    var wire_two: [4096]u8 = undefined;
    const first = try peer_tx.encrypt(.handshake, flight[0..split_at], &wire_one);
    const second = try peer_tx.encrypt(.handshake, flight[split_at..flight_len], &wire_two);

    try testing.expectEqual(Event.none, try server.handleRecord(first, &server_out));
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expectEqual(split_at, server.ch_buf.len);
    try testing.expect(mem.allEqual(u8, reassembly[split_at..], 0xc7));

    switch (scenario) {
        .complete => {
            try testing.expectEqual(Event.none, try server.handleRecord(second, &server_out));
            try testing.expect(server.isConnected());
            try testing.expectEqualSlices(
                u8,
                clientEcdsaCertDer(),
                server.clientCertificateDer().?,
            );
            try testing.expectEqual(@as(usize, 0), server.ch_buf.len);
            try testing.expect(mem.allEqual(u8, reassembly[0..flight_len], 0));
        },
        .bad_finished => {
            try testing.expectError(
                error.InvalidVerifyData,
                server.handleRecord(second, &server_out),
            );
            try testing.expectEqual(.wait_client_finished, server.state());
            try testing.expectEqual(@as(usize, 0), server.ch_buf.len);
            try testing.expect(mem.allEqual(u8, reassembly[0..flight_len], 0));
        },
        .pending_deinit => {
            server.deinit();
            server_deinited = true;
            try testing.expect(mem.allEqual(u8, reassembly[0..split_at], 0));
            try testing.expect(mem.allEqual(u8, reassembly[split_at..], 0xc7));
        },
    }
}

test "handleRecord: fragmented mTLS client flight reuses reassembly and zeroes it" {
    try expectFragmentedClientAuthFlight(.complete);
    try expectFragmentedClientAuthFlight(.bad_finished);
    try expectFragmentedClientAuthFlight(.pending_deinit);
}

// RFC 8446 §4.4.2, §4.4.3, §4.4.4, §5.1 — an unfragmented mTLS client
// Certificate + CertificateVerify + Finished flight completes through
// handleRecord with no reassembly storage, because the zero-copy fast path
// parses the record payload in place.
test "handleRecord: unfragmented mTLS client flight needs no reassembly" {
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    client.core.credentials = try .init(
        .init(&.{clientEcdsaCertDer()}),
        client_signer.signer(),
    );

    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var flight: [4096]u8 = undefined;
    const flight_len = try captureClientAuthFlight(
        &client,
        &server,
        &client_out,
        &server_out,
        &flight,
    );
    try testing.expect(flight_len > 64);

    var peer_tx = try peer_layer.fromServerRx(&server);
    defer peer_tx.deinit();
    var wire: [4096]u8 = undefined;
    const record = try peer_tx.encrypt(.handshake, flight[0..flight_len], &wire);
    try testing.expectEqual(Event.none, try server.handleRecord(record, &server_out));
    try testing.expect(server.isConnected());
    try testing.expectEqualSlices(
        u8,
        clientEcdsaCertDer(),
        server.clientCertificateDer().?,
    );
    try testing.expectEqual(@as(usize, 0), server.fin_fallback.len);
    try testing.expectEqual(@as(usize, 0), server.ch_buf.len);
}

// RFC 8446 §4.4.2, §4.4.3, §4.4.4, §5.1 — splitting the same mTLS client
// flight across encrypted records overflows the 64-byte fallback and is
// rejected with UnexpectedMessage when no reassembly storage was supplied.
test "handleRecord: fragmented mTLS client flight without reassembly is rejected" {
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    client.core.credentials = try .init(
        .init(&.{clientEcdsaCertDer()}),
        client_signer.signer(),
    );

    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var flight: [4096]u8 = undefined;
    const flight_len = try captureClientAuthFlight(
        &client,
        &server,
        &client_out,
        &server_out,
        &flight,
    );
    try testing.expect(flight_len > 64);
    const split_at: usize = 20;

    var peer_tx = try peer_layer.fromServerRx(&server);
    defer peer_tx.deinit();
    var wire_one: [4096]u8 = undefined;
    var wire_two: [4096]u8 = undefined;
    const first = try peer_tx.encrypt(.handshake, flight[0..split_at], &wire_one);
    const second = try peer_tx.encrypt(.handshake, flight[split_at..flight_len], &wire_two);

    try testing.expectEqual(Event.none, try server.handleRecord(first, &server_out));
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expectEqual(split_at, server.fin_fallback.len);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(second, &server_out),
    );
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expectEqual(@as(usize, 0), server.fin_fallback.len);
    try testing.expect(mem.allEqual(u8, server.fin_fallback.buffer[0..split_at], 0));
}

// RFC 8446 §5.1 — an interleaved non-handshake encrypted record while a
// Finished fragment is pending is rejected with UnexpectedMessage, which
// maps to a fatal unexpected_message alert.
test "handleRecord: rejects interleaved alert during Finished fragment reassembly" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    // Encode the client Finished and take the first 4 bytes (header only).
    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| blk: {
            var client_finished_key = s.clientFinishedKey();
            defer client_finished_key.secureZero();
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };

    // First fragment: 4-byte handshake header only.
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var wire1: [128]u8 = undefined;
    const rec1 = try client_tx.encrypt(.handshake, fin[0..handshake_header_len], &wire1);

    // Encrypt a fatal interleaved alert with seq=1.
    var alert_msg: [2]u8 = undefined;
    _ = alert.encode(&alert_msg, .fatal, .unexpected_message) catch unreachable;
    var alert_wire: [64]u8 = undefined;
    const alert_rec = try client_tx.encrypt(.alert, &alert_msg, &alert_wire);

    var out: [64]u8 = undefined;
    const ev1 = try server.handleRecord(wire1[0..rec1.len], &out);
    try testing.expectEqual(Event.none, ev1);

    // The interleaved alert must be rejected with UnexpectedMessage.
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(alert_wire[0..alert_rec.len], &out),
    );
    try testing.expectEqual(.wait_client_finished, server.state());
}

// RFC 8446 §5.1 — a plaintext outer record interleaved while a Finished
// fragment is pending is also rejected before normal CCS/alert handling.
test "handleRecord: rejects plaintext alert during Finished fragment reassembly" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.core.suite) {
        inline .sha256, .sha384 => |*s| blk: {
            var client_finished_key = s.clientFinishedKey();
            defer client_finished_key.secureZero();
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var wire1: [128]u8 = undefined;
    const rec1 = try client_tx.encrypt(.handshake, fin[0..handshake_header_len], &wire1);
    var out: [64]u8 = undefined;
    try testing.expectEqual(Event.none, try server.handleRecord(wire1[0..rec1.len], &out));

    var alert_rec = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x00 };
    try testing.expectError(error.UnexpectedMessage, server.handleRecord(&alert_rec, &out));
}

// RFC 8446 §6.2 — an encrypted fatal alert while waiting for the client
// Finished aborts and records the peer's exact level/description (#85).
test "handleRecord: encrypted fatal alert while waiting for Finished records detail" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var wire: [64]u8 = undefined;
    const fatal = [_]u8{ 0x02, 0x28 }; // fatal, handshake_failure
    const rec = try client_tx.encrypt(.alert, &fatal, &wire);

    var out: [64]u8 = undefined;
    try testing.expect(server.lastPeerAlert() == null);
    try testing.expectError(error.PeerAlert, server.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.wait_client_finished, server.state());
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        server.lastPeerAlert(),
    );
}

// RFC 8446 §6 — once handshake traffic keys are installed, alerts are protected;
// a plaintext outer alert while waiting for client Finished is unexpected.
test "handleRecord: rejects plaintext alert while waiting for Finished" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    var alert_rec = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x00 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, server.handleRecord(&alert_rec, &out));
}

// RFC 8446 §5.1 — encrypted handshake records must carry a non-empty
// handshake fragment while waiting for client Finished.
test "handleRecord: rejects zero-length encrypted handshake while waiting for Finished" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [2048]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [1024]u8 = undefined;
    _ = try sendTestFlight(&server, &flight_out);

    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var wire: [64]u8 = undefined;
    const rec = try client_tx.encrypt(.handshake, "", &wire);

    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(wire[0..rec.len], &out),
    );
}

// RFC 8446 §5.1 — handshake header (first 4 bytes of the handshake message)
// may itself be split across TLS records. The server buffers partial header
// bytes until enough have arrived to validate the handshake type and compute
// the expected total message length.
test "handleRecord: reassembles ClientHello when handshake header is split after 1 byte" {
    const client_keypair: x25519.KeyPair = try .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{"h2"},
    );

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;

    // Record 1: just the first byte of the handshake header (handshake type = 0x01).
    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, 1);
    hdr1.write(rec1[0..frame.header_len]);
    rec1[frame.header_len] = ch_msg[0]; // handshake type byte
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + 1], &out);
    try testing.expectEqual(Event.none, ev1);

    // Record 2: remaining 3 bytes of handshake header plus the full body.
    const remaining = ch_msg.len - 1;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch_msg[1..]);
    const ev2 = try hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out);
    try testing.expectEqual(.wait_client_finished, hs.state());
    _ = ev2.write;
}

// RFC 8446 §5.1 — a fragmented KeyUpdate (RECORD_LENGTH=1 style) is
// reassembled across handshake records and processed correctly.
test "handleRecord: server reassembles 1-byte fragmented KeyUpdate(update_requested)" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var server_tx_old = try peer_layer.fromServerTx(&server);
    defer server_tx_old.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    const ku_req = @backingInt(KeyUpdateRequest.update_requested);
    const ku_parts = [_][]const u8{
        &[_]u8{ku_type},
        &[_]u8{0x00},
        &[_]u8{0x00},
        &[_]u8{0x01},
        &[_]u8{ku_req},
    };

    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;

    // Feed first 4 bytes — server accumulates in ku_frag, returns .none.
    for (ku_parts[0..4]) |part| {
        var wire_buf: [64]u8 = undefined;
        const wire = try client_tx.encrypt(.handshake, part, &wire_buf);
        @memcpy(rx_buf[0..wire.len], wire);
        const ev = try server.handleRecord(rx_buf[0..wire.len], &out);
        try testing.expectEqual(Event.none, ev);
    }

    // Feed final byte — server completes reassembly and responds.
    {
        var wire_buf: [64]u8 = undefined;
        const wire = try client_tx.encrypt(.handshake, ku_parts[4], &wire_buf);
        @memcpy(rx_buf[0..wire.len], wire);
        const ev = try server.handleRecord(rx_buf[0..wire.len], &out);
        try testing.expect(ev == .key_update);
        try testing.expectEqual(true, ev.key_update.rx);
        try testing.expectEqual(true, ev.key_update.tx);
        const resp = ev.key_update.response.?;
        var resp_buf: [64]u8 = undefined;
        @memcpy(resp_buf[0..resp.len], resp);

        // Response: KeyUpdate(update_not_requested), encrypted under OLD tx key.
        const dec = try server_tx_old.decrypt(resp_buf[0..resp.len]);
        try testing.expectEqual(.handshake, dec.content_type);
        try testing.expectEqualSlices(u8, &.{
            @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
            @backingInt(KeyUpdateRequest.update_not_requested),
        }, dec.content);
        server.completeWrite();
    }

    // Server rx keys ratcheted; app data under new client key must decrypt.
    var client_tx_1 = try peer_layer.fromServerRx(&server);
    defer client_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try client_tx_1.encrypt(.application_data, "after", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev_after = try server.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "after", ev_after.application_data);
}

// RFC 8446 §4.6.3 — fragmented KeyUpdate(update_not_requested) ratchets only
// the receive key with no response.
test "handleRecord: fragmented KeyUpdate(update_not_requested) works" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    const ku_nr = @backingInt(KeyUpdateRequest.update_not_requested);
    const ku_parts = [_][]const u8{
        &[_]u8{ku_type},
        &[_]u8{0x00},
        &[_]u8{0x00},
        &[_]u8{0x01},
        &[_]u8{ku_nr},
    };

    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;

    for (ku_parts[0..]) |part| {
        var wire_buf: [64]u8 = undefined;
        const wire = try client_tx.encrypt(.handshake, part, &wire_buf);
        @memcpy(rx_buf[0..wire.len], wire);
        const ev = try server.handleRecord(rx_buf[0..wire.len], &out);
        // The final fragment completes the KeyUpdate and surfaces as
        // key_update with rx=true, tx=false, response=null. Earlier
        // fragments return .none while reassembly is in progress.
        if (ev == .key_update) {
            try testing.expectEqual(true, ev.key_update.rx);
            try testing.expectEqual(false, ev.key_update.tx);
            try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);
        } else {
            try testing.expectEqual(Event.none, ev);
        }
    }

    // Server rx ratcheted; app data under new key works.
    var client_tx_1 = try peer_layer.fromServerRx(&server);
    defer client_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try client_tx_1.encrypt(.application_data, "data", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev_after = try server.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "data", ev_after.application_data);
}

// RFC 8446 §5.1 — a non-KeyUpdate handshake fragment must be rejected.
test "handleRecord: non-KeyUpdate fragment starts are rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const bad_type: u8 = @backingInt(HandshakeType.finished);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{bad_type}, &wire_buf);

    var out: [256]u8 = undefined;
    const result = server.handleRecord(wire, &out);
    try testing.expectError(error.UnexpectedMessage, result);
}

// RFC 8446 §5.1 — a KeyUpdate immediately preceding a key change must align
// with a record boundary and is rejected before ratcheting if trailing bytes
// share its record.
test "handleRecord: KeyUpdate with trailing record bytes is rejected before ratchet" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    const ku_nr = @backingInt(KeyUpdateRequest.update_not_requested);
    const bad = [_]u8{ ku_type, 0x00, 0x00, 0x01, ku_nr, 0xff };

    var wire_buf: [128]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &bad, &wire_buf);
    var rx_buf: [128]u8 = undefined;
    @memcpy(rx_buf[0..wire.len], wire);
    var out: [256]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire.len], &out),
    );
    try testing.expectEqual(@as(usize, 0), server.ku_frag.len);

    const app_wire = try client_tx.encrypt(.application_data, "old epoch", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try server.handleRecord(rx_buf[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "old epoch", ev.application_data);
}

// RFC 8446 §5.1 — interleaving application data during fragment reassembly
// is rejected and clears the fragment state.
test "handleRecord: app-data interleaving during KeyUpdate reassembly is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;
    @memcpy(rx_buf[0..wire.len], wire);
    _ = try server.handleRecord(rx_buf[0..wire.len], &out);
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);

    const app_wire = try client_tx.encrypt(.application_data, "nope", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..app_wire.len], &out),
    );
    try testing.expectEqual(@as(usize, 0), server.ku_frag.len);
}

// RFC 8446 §5.1 — direct application-data receive must preserve the same
// fragmented-KeyUpdate record interlock as handleRecord.
test "receiveApplicationData: app-data interleaving during KeyUpdate reassembly is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    var out: [256]u8 = undefined;
    _ = try server.handleRecord(wire, &out);
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);

    const app_wire = try client_tx.encrypt(.application_data, "nope", &wire_buf);
    try testing.expectError(error.UnexpectedRecord, server.receiveApplicationData(app_wire));
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);
}

// RFC 8446 §5.1 — interleaving an alert during fragment reassembly is rejected
// before alert handling and clears the fragment state.
test "handleRecord: alert interleaving during KeyUpdate reassembly is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;
    @memcpy(rx_buf[0..wire.len], wire);
    _ = try server.handleRecord(rx_buf[0..wire.len], &out);
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);

    var alert_msg: [2]u8 = undefined;
    _ = alert.encode(&alert_msg, .fatal, .unexpected_message) catch unreachable;
    const alert_wire = try client_tx.encrypt(.alert, &alert_msg, &wire_buf);
    @memcpy(rx_buf[0..alert_wire.len], alert_wire);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..alert_wire.len], &out),
    );
    try testing.expectEqual(@as(usize, 0), server.ku_frag.len);
}

// RFC 8446 §6.1/§6.2 — connected close_notify is a clean close and never sets
// lastPeerAlert; a connected fatal alert records its exact level/description
// for the caller to log after error.PeerAlert (#85).
test "handleRecord: connected close_notify is clean, fatal alert records detail" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();
    var out: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    var wire_buf: [64]u8 = undefined;

    try testing.expect(server.lastPeerAlert() == null);
    const close_notify = [_]u8{ 0x01, 0x00 }; // warning, close_notify
    const close_rec = try client_tx.encrypt(.alert, &close_notify, &wire_buf);
    @memcpy(rx_buf[0..close_rec.len], close_rec);
    try testing.expectEqual(
        Event.closed,
        try server.handleRecord(rx_buf[0..close_rec.len], &out),
    );
    try testing.expect(server.lastPeerAlert() == null);

    const fatal = [_]u8{ 0x02, 0x0a }; // fatal, unexpected_message
    const fatal_rec = try client_tx.encrypt(.alert, &fatal, &wire_buf);
    @memcpy(rx_buf[0..fatal_rec.len], fatal_rec);
    try testing.expectError(error.PeerAlert, server.handleRecord(rx_buf[0..fatal_rec.len], &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        server.lastPeerAlert(),
    );
}

// RFC 8446 §5.1 — a zero-length encrypted handshake record during fragment
// reassembly is rejected and clears the fragment state.
test "handleRecord: zero-length handshake during KeyUpdate reassembly is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try peer_layer.fromServerRx(&server);
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;
    @memcpy(rx_buf[0..wire.len], wire);
    _ = try server.handleRecord(rx_buf[0..wire.len], &out);
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);

    const empty_wire = try client_tx.encrypt(.handshake, "", &wire_buf);
    @memcpy(rx_buf[0..empty_wire.len], empty_wire);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..empty_wire.len], &out),
    );
    try testing.expectEqual(@as(usize, 0), server.ku_frag.len);
}

// RFC 8446 §4.1.2 — the 3-byte handshake message body-length field is
// attacker-controlled. A body_len of 0xFFFFFF must be rejected by the
// `total > buffer.len` bounds check, not overflow u24 arithmetic before it.
// Regression for the #72 narrow-arithmetic class (audit S6, site 1):
// line ~1467 evaluated `handshake_header_len + body_len` in u24.
test "handleRecord: ClientHello body_len 0xFFFFFF rejected without overflow (fast path)" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var out: [64]u8 = undefined;
    // 16 03 03 00 04 = handshake record, 4-byte body.
    // 01 FF FF FF = ClientHello, body length 0xFFFFFF (overflows u24 when
    // added to the 4-byte header before the bounds check).
    var rec = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x04, 0x01, 0xFF, 0xFF, 0xFF };
    try testing.expectError(error.IncompleteRecord, hs.handleRecord(&rec, &out));
}

// RFC 8446 §4.1.2, §5.1 — the split-header reassembly path assembles the
// 4-byte handshake header across records, then computes the expected total
// from the assembled body_len. A body_len of 0xFFFFFF must be rejected by
// the `ch_expected > buffer.len` check, not overflow u24 at the addition.
// Regression for the #72 narrow-arithmetic class (audit S6, site 2):
// line ~1423 evaluated `handshake_header_len + body_len_assembled` in u24.
test "handleRecord: split-header reassembly body_len 0xFFFFFF rejected without overflow" {
    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.bindStorage(.{ .reassembly = &reassembly });
    var out: [256]u8 = undefined;

    // Record 1: 3 bytes of the handshake header (type + first 2 len bytes).
    // body.len < handshake_header_len → buffered, ch_expected stays 0.
    var rec1 = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x03, 0x01, 0xFF, 0xFF };
    try testing.expectEqual(Event.none, try hs.handleRecord(&rec1, &out));
    try testing.expectEqual(@as(usize, 0), hs.ch_expected);

    // Record 2: final header byte 0xFF → assembled header 01 FF FF FF,
    // body_len_assembled = 0xFFFFFF. The addition must not overflow u24.
    var rec2 = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x01, 0xFF };
    try testing.expectError(error.IncompleteRecord, hs.handleRecord(&rec2, &out));
}

// #81 — same contract as the client: the ClientHello reassembly buffer is lent,
// so `deinit` zeroes its own inline secrets and leaves this alone.
test "deinit leaves caller-owned buffers to the caller" {
    var reassembly: [ch_reassembly_buffer_size]u8 = @splat(0xc7);

    var hs: ServerHandshake = .init(.{}, try testConfig(try .generate()));
    hs.bindStorage(.{ .reassembly = &reassembly });
    hs.deinit();

    try testing.expect(mem.allEqual(u8, &reassembly, 0xc7));
}

// #81 — the client leaf public key lives in caller-lent storage; server
// deinit while waiting for CertificateVerify must leave every byte alone.
test "deinit leaves the server's leaf key storage to the caller" {
    var storage: [ServerHandshake.leaf_key_storage_len]u8 = @splat(0xa5);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.core.policy.insecure_no_chain_anchor = true;
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(try .generate()),
            .random = .zero,
            .leaf_key_storage = &storage,
        },
    );
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    _ = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );

    var client_tx = try peer_layer.fromClientTx(&client);
    defer client_tx.deinit();
    var cert_buf: [2048]u8 = undefined;
    const cert_msg = try certificate.encode(&cert_buf, &.{}, &.{clientEcdsaCertDer()});
    var cert_record_buf: [4096]u8 = undefined;
    const cert_record = try client_tx.encrypt(.handshake, cert_msg, &cert_record_buf);
    try testing.expectEqual(.none, try server.handleRecord(cert_record, &server_out));
    try testing.expectEqual(
        handshake_core.Server.State.wait_client_verify,
        server.core.state(),
    );
    const expected = storage;
    try testing.expect(!mem.allEqual(u8, &expected, 0xa5));
    server.deinit();
    try testing.expectEqualSlices(u8, &expected, &storage);
}

// RFC 8446 §4.1.2, §4.2.11 — non-HRR ClientHello acceptance invokes PskLookup
// once per matching identity (not twice via retry capture) and wipes the
// transient PSK bytes after ServerHello derivation; extractEstablished zeroes
// the full handshake suite, including its now-unusable resumption_master.
test "acceptClientHello: single PSK lookup and extractEstablished wipes handshake suite" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "single-lookup-ticket";
    var ticket: ClientHandshake.SessionTicket = .init(0x1000, 3600, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.server_name.appendSliceAssumeCapacity("ztls.server.test");

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch = try client.startWithPsk(&client_out, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 500,
    } });
    client.completeWrite();

    const CounterLookup = struct {
        const Self = @This();
        calls: usize = 0,
        seen_age: u32 = 0,

        fn get(ctx: *anyopaque, query: *const PskQuery, entry: *PskEntry) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.seen_age = query.obfuscated_ticket_age;
            if (!mem.eql(u8, query.identity, identity)) return false;
            if (query.server_name == null or !mem.eql(u8, query.server_name.?, "ztls.server.test"))
                return false;
            entry.* = .init(&psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    var counter: CounterLookup = .{};
    var server: ServerHandshake = .init(
        .{ .psk_lookup = .{ .context = &counter, .lookup = CounterLookup.get } },
        .{ .keypairs = try .init(try .generate()), .random = .zero },
    );
    defer server.deinit();

    var server_out: [4096]u8 = undefined;
    const sh = try server.acceptClientHello(ch, &server_out);
    server.completeWrite();
    try testing.expectEqual(@as(usize, 1), counter.calls);
    try testing.expectEqual(@as(u32, 0x1000 +% 500), counter.seen_age);
    // Transient PSK bytes are zeroed once ServerHello derives handshake secrets.
    try testing.expectEqual(@as(usize, 0), server.core.phase.wait_flight.pending_psk_secret.len);

    _ = try client.handleRecord(server_out[0..sh.len], &client_out);
    const flight = (try server.sendServerFlight(&server_out)).?;
    server.completeWrite();
    const fin = (try client.handleRecord(server_out[0..flight.len], &client_out)).write;
    client.completeWrite();
    _ = try server.handleRecord(client_out[0..fin.len], &server_out);

    try testing.expect(client.isConnected());
    try testing.expect(client.isResumed());
    try testing.expect(server.isConnected());
    try testing.expect(server.isResumed());

    // A resumed handshake still carries a key_share (this engine offers
    // psk_dhe_ke), so both roles report the group the key exchange used.
    try testing.expect(client.negotiatedGroup() != null);
    try testing.expectEqual(client.negotiatedGroup().?, server.negotiatedGroup().?);
    if (capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        try testing.expectEqual(.x25519_mlkem768, client.negotiatedGroup().?);

    var established = server.extractEstablished();
    defer established.deinit();
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, established.suite.suite());
    try testing.expect(!mem.allEqual(u8, established.suite.clientSecretBytes(), 0));
    try testing.expect(!mem.allEqual(u8, established.suite.serverSecretBytes(), 0));
    switch (server.core.suite) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*arm| {
            try testing.expect(mem.allEqual(u8, mem.asBytes(arm), 0));
        },
    }
}

// RFC 9257 §6 — external PSK authentication is not session resumption: both
// roles report isResumed() == false while still skipping server certificates.
test "external PSK: both roles report isResumed() == false" {
    const identity = "ext-not-resumed";
    const psk: [32]u8 = @splat(0x73);
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch = try client.startWithPsk(&client_out, .{ .external = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } });
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(try .generate()), .random = .zero },
    );
    defer server.deinit();

    var server_out: [4096]u8 = undefined;
    const sh = try server.acceptClientHello(ch, &server_out);
    server.completeWrite();
    _ = try client.handleRecord(server_out[0..sh.len], &client_out);
    const flight = (try server.sendServerFlight(&server_out)).?;
    server.completeWrite();
    const fin = (try client.handleRecord(server_out[0..flight.len], &client_out)).write;
    client.completeWrite();
    _ = try server.handleRecord(client_out[0..fin.len], &server_out);

    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expect(client.core.serverSelectedPsk());
    try testing.expect(server.core.selectedPsk() != null);
    try testing.expect(!client.isResumed());
    try testing.expect(!server.isResumed());
}

// Native ML-KEM key handles carry the FIPS 203 private seed inline. The
// ServerHello commit moves the handle into retired state and overwrites the
// phase union with a smaller variant; the source bytes must be wiped so the
// seed does not survive in the union tail or past deinit. M-1.
test "native: standalone ML-KEM seed is wiped when ServerHello commits" {
    if (comptime backend.active != .native) return error.SkipZigTest;
    if (!capabilities.supportsKemGroup(.client, .mlkem768) or
        !capabilities.supportsKemGroup(.server, .mlkem768)) return error.SkipZigTest;

    const enabled = [_]NamedGroup{.mlkem768};
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .empty,
        .kem_groups = &enabled,
        .key_share_groups = &enabled,
    });
    client.core.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    const key = client.core.phase.wait_server_hello.standalone_kem_keys[0].?;
    const seed = key.mlkem_key.key.seed;

    var server: ServerHandshake = .init(
        .{ .kem_groups = &enabled },
        try testConfig(try .generate()),
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);
    try testing.expectEqual(ClientHandshake.State.wait_ee, client.state());
    try testing.expectEqual(@as(?usize, null), mem.find(u8, mem.asBytes(&client), seed[0..]));
    try testing.expect(client.core.keypairs == null);
}

// RFC 8449 §4, RFC 8446 §4.4.2-§4.4.4 — with a small negotiated
// record_size_limit and client authentication, the client's second flight
// (Certificate + CertificateVerify + Finished) must be split across records
// instead of failing with PlaintextTooLarge, and the server reassembles it.
test "record_size_limit: fragmented client second flight completes with client auth" {
    const client_keypair: x25519.KeyPair = try .generate();
    const server_keypair: x25519.KeyPair = try .generate();

    var client_reassembly: [ClientHandshake.recommended_handshake_storage]u8 = undefined;
    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &test_client_leaf_key_storage,
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
        .record_size_limit = 256,
        .reassembly = &client_reassembly,
    });
    defer client.deinit();
    var client_signer: signature.PrivateKey = try .fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.core.credentials = try .init(.init(&.{clientEcdsaCertDer()}), client_signer.signer());

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server_cert_storage: [1024]u8 = undefined;
    var server_reassembly: [ch_reassembly_buffer_size]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
            .record_size_limit = 256,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .leaf_key_storage = &test_server_leaf_key_storage,
            .client_cert_buffer = &server_cert_storage,
        },
    );
    defer server.deinit();
    server.bindStorage(.{ .reassembly = &server_reassembly });
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try sendAuthenticatedScenario(
        &server,
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    try testing.expect(try expectProtectedRecordLimit(flight_record, 256) > 1);
    const client_finished = try clientAcceptServerFlight(&client, flight_record, &client_out, 256);
    try testing.expect(try expectProtectedRecordLimit(client_finished, 256) > 1);
    client.completeWrite();

    var rest = client_finished;
    while (rest.len != 0) {
        const header = try frame.parseHeader(rest);
        const record_len = frame.header_len + @as(usize, header.length());
        var record_buf: [512]u8 = undefined;
        @memcpy(record_buf[0..record_len], rest[0..record_len]);
        const event = try server.handleRecord(record_buf[0..record_len], &server_out);
        try testing.expect(event == .none);
        rest = rest[record_len..];
    }
    try testing.expectEqual(.connected, server.state());
    try testing.expect(client.isConnected());
    try testing.expectEqualSlices(u8, clientEcdsaCertDer(), server.clientCertificateDer().?);
}
