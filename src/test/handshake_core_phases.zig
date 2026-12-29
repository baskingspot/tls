//! Post-error invariance for the phase-isolated handshake core (#242).

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const fixtures = @import("fixtures");

const capabilities = @import("../capabilities.zig");
const certificate = @import("../certificate.zig");
const client_hello = @import("../client_hello.zig");
const encrypted_extensions = @import("../encrypted_extensions.zig");
const handshake = @import("../handshake.zig");
const core = @import("../handshake_core.zig");
const Client = core.Client;
const KeyPairs = @import("../handshake_key_pairs.zig").KeyPairs;
const kex = @import("../kex.zig");
const level = @import("../level.zig");
const server_hello = @import("../server_hello.zig");
const signature = @import("../signature.zig");

fn testPolicy() certificate.Policy {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    return policy;
}

/// Group used where a test needs a legal HelloRetryRequest. RFC 8446 §4.1.4
/// forbids retrying to a group the client already shared, and this encoder
/// advertises exactly what it shares except for an advertised-only hybrid
/// group. Approved-only builds have none, so those tests skip.
const hrr_group: kex.NamedGroup = .x25519_mlkem768;

fn hrrOfferable() bool {
    return capabilities.supportsHybridGroup(.client, hrr_group);
}

const hrr_policy: capabilities.HybridPolicy = .{
    .supported_groups = &.{hrr_group},
    .initial_key_share = null,
};

fn startHrrClient(slots: []level.Output, ch_out: []u8, ch_len: *u32) !Client {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: Client = .init(slots, testPolicy());
    errdefer client.deinit();
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    client.offerHybrid(hrr_policy);
    const ch = try client.startEncoded(ch_out, .zero, keypairs, null, &.{}, &.{});
    ch_len.* = @intCast(ch.len);
    while (client.next()) |_| {}
    return client;
}

fn startClient(slots: []level.Output, ch_out: []u8, ch_len: *u32) !Client {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var client: Client = .init(slots, testPolicy());
    errdefer client.deinit();
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    const ch = try client.startEncoded(ch_out, .zero, keypairs, null, &.{}, &.{});
    ch_len.* = @intCast(ch.len);
    while (client.next()) |_| {}
    return client;
}

fn serverShareForTest(keypairs: *const KeyPairs) server_hello.KeyShare {
    if (comptime capabilities.supportsGroup(.client, .x25519))
        return .{ .x25519 = &keypairs.x25519.public_key.data };
    return .{ .secp256r1 = &keypairs.p256.public_key.data };
}

fn clientAfterMessages(slots: []level.Output, wanted: u8) !Client {
    var ch_buf: [2048]u8 = undefined;
    var ch_len: u32 = 0;
    var client = try startClient(slots, &ch_buf, &ch_len);
    errdefer client.deinit();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    defer server.deinit();
    var shares: [core.peer_share_storage_len]u8 = undefined;
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&shares);
    try server.provideClientHello(.plaintext, ch_buf[0..ch_len], .aes_128_gcm_sha256);

    const share = serverShareForTest(&server_keys);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x42),
        &.{},
        .aes_128_gcm_sha256,
        &share,
    );
    try server.provideServerHello(.plaintext, sh);
    while (server.next()) |_| {}
    var private_key: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer private_key.deinit();
    var flight_buf: [2048]u8 = undefined;
    const credentials: core.Credentials = try .init(
        .{ .single = &fixtures.server_ecdsa_cert_der },
        private_key.signer(),
    );
    try server.sendFlight(credentials, null, &flight_buf);
    try client.provide(.plaintext, sh);
    while (client.next()) |_| {}

    var seen: u8 = 0;
    while (server.next()) |output| switch (output) {
        .message => |message| {
            if (seen < wanted) try client.provideHandshake(.handshake, message.bytes);
            seen += 1;
        },
        else => {},
    };
    return client;
}

/// The group `startClient`'s first flight puts on the wire: X25519 where the
/// build advertises it, P-256 in an approved-only row.
fn firstFlightGroupForClient() kex.NamedGroup {
    return if (capabilities.supportsGroup(.client, .x25519)) .x25519 else .secp256r1;
}

fn expectFinishedRefused(client: *Client) !void {
    var out: [128]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, client.sendClientFinished(&out));
}

// RFC 8446 §4.1.3, Appendix A.1 — a rejected ServerHello leaves the original
// wait phase intact, including the ability to accept a valid ServerHello later.
test "handshake core phases: rejected ServerHello is retry-safe" {
    var slots: [16]level.Output = undefined;
    var ch_buf: [2048]u8 = undefined;
    var ch_len: u32 = 0;
    var client = try startClient(&slots, &ch_buf, &ch_len);
    defer client.deinit();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();
    const share = serverShareForTest(&server_keys);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x42),
        &.{},
        .aes_128_gcm_sha256,
        &share,
    );
    sh_buf[3] +%= 1;
    for (0..2) |_| {
        try testing.expectError(error.InvalidHandshakeLength, client.provide(.plaintext, sh));
        try testing.expectEqual(Client.State.wait_server_hello, client.state());
        try expectFinishedRefused(&client);
    }
    sh_buf[3] -%= 1;
    try client.provide(.plaintext, sh);
    try testing.expectEqual(Client.State.wait_encrypted_extensions, client.state());
}

// RFC 8446 §4.1.4, §4.4.1 — HRR transcript changes commit only after parsing
// succeeds, so a malformed retry cannot poison a later valid retry.
test "handshake core phases: rejected HelloRetryRequest is retry-safe" {
    if (!hrrOfferable()) return error.SkipZigTest;
    var slots: [16]level.Output = undefined;
    var ch_buf: [2048]u8 = undefined;
    var ch_len: u32 = 0;
    var client = try startHrrClient(&slots, &ch_buf, &ch_len);
    defer client.deinit();
    var hrr_buf: [128]u8 = undefined;
    const hrr = try server_hello.encodeHelloRetryRequest(
        &hrr_buf,
        &.{},
        .aes_128_gcm_sha256,
        hrr_group,
    );
    hrr_buf[3] +%= 1;
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidHandshakeLength,
            client.acceptHelloRetryRequest(.plaintext, hrr),
        );
        try testing.expectEqual(Client.State.wait_server_hello, client.state());
        var out: [2048]u8 = undefined;
        var keys: KeyPairs = try .init(try .generate());
        defer keys.secureZero();
        try testing.expectError(
            error.UnexpectedMessage,
            client.sendClientHello2(hrr_group, .zero, keys, &out),
        );
    }
    hrr_buf[3] -%= 1;
    _ = try client.acceptHelloRetryRequest(.plaintext, hrr);
    try testing.expectEqual(Client.State.wait_client_hello2, client.state());
}

// RFC 8446 §4.1.4 — the core client itself rejects an HRR for a group it
// already keyed, and one it never advertised. The record adapter has its own
// checks; these assert the core, which is public, does not rely on them.
test "handshake core phases: HRR for an already-shared group is rejected" {
    var slots: [16]level.Output = undefined;
    var ch_buf: [2048]u8 = undefined;
    var ch_len: u32 = 0;
    var client = try startClient(&slots, &ch_buf, &ch_len);
    defer client.deinit();
    // The classical first flight shares exactly the groups it advertises, so
    // any classical retry is a retry to an already-shared group.
    const shared = firstFlightGroupForClient();
    var hrr_buf: [128]u8 = undefined;
    const hrr = try server_hello.encodeHelloRetryRequest(
        &hrr_buf,
        &.{},
        .aes_128_gcm_sha256,
        shared,
    );
    try testing.expectError(
        error.IllegalParameter,
        client.acceptHelloRetryRequest(.plaintext, hrr),
    );
    try testing.expectEqual(Client.State.wait_server_hello, client.state());
}

// RFC 8446 §4.1.4 — and it rejects a group the ClientHello never advertised.
// This encoder advertises P-384 only when it shares one, so no first flight
// from `startClient` lists it; the test therefore runs in every build,
// including approved-only, which keeps HRR coverage on that lane.
test "handshake core phases: HRR for an unadvertised group is rejected" {
    var slots: [16]level.Output = undefined;
    var ch_buf: [2048]u8 = undefined;
    var ch_len: u32 = 0;
    var client = try startClient(&slots, &ch_buf, &ch_len);
    defer client.deinit();
    var hrr_buf: [128]u8 = undefined;
    const hrr = try server_hello.encodeHelloRetryRequest(
        &hrr_buf,
        &.{},
        .aes_128_gcm_sha256,
        .secp384r1,
    );
    try testing.expectError(
        error.UnsupportedKeyShareGroup,
        client.acceptHelloRetryRequest(.plaintext, hrr),
    );
    try testing.expectEqual(Client.State.wait_server_hello, client.state());
}

// RFC 8446 §4.3.1 — malformed EncryptedExtensions neither advances the phase
// nor partially appends it to the transcript.
test "handshake core phases: rejected EncryptedExtensions is retry-safe" {
    var slots: [16]level.Output = undefined;
    var client = try clientAfterMessages(&slots, 0);
    defer client.deinit();
    const malformed = [_]u8{ 8, 0, 0, 2, 0, 1 };
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidExtensionLength,
            client.provideHandshake(.handshake, &malformed),
        );
        try testing.expectEqual(Client.State.wait_encrypted_extensions, client.state());
        try expectFinishedRefused(&client);
    }
    var ee_buf: [16]u8 = undefined;
    const valid = try encrypted_extensions.encode(&ee_buf, null, false, null);
    try client.provideHandshake(.handshake, valid);
    try testing.expectEqual(Client.State.wait_certificate, client.state());
}

// RFC 8446 §4.4.2 — a rejected Certificate cannot install a leaf key or make
// CertificateVerify the active phase.
test "handshake core phases: rejected Certificate is retry-safe" {
    var slots: [16]level.Output = undefined;
    var client = try clientAfterMessages(&slots, 1);
    defer client.deinit();
    var cert_buf: [2048]u8 = undefined;
    const cert = try certificate.encode(&cert_buf, &.{}, &.{&fixtures.server_ecdsa_cert_der});
    cert_buf[3] -%= 1;
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidHandshakeLength,
            client.provideHandshake(.handshake, cert),
        );
        try testing.expectEqual(Client.State.wait_certificate, client.state());
        try expectFinishedRefused(&client);
    }
    cert_buf[3] +%= 1;
    try client.provideHandshake(.handshake, cert);
    try testing.expectEqual(Client.State.wait_certificate_verify, client.state());
}

// RFC 8446 §4.4.3 — a bad CertificateVerify leaves the retained leaf scoped to
// the same phase and refuses Finished on every repeated call.
test "handshake core phases: rejected CertificateVerify is retry-safe" {
    var slots: [16]level.Output = undefined;
    var client = try clientAfterMessages(&slots, 2);
    defer client.deinit();
    var cv_buf: [128]u8 = undefined;
    const invalid_signature: [64]u8 = @splat(0);
    const cv = try certificate.encodeCertificateVerify(
        &cv_buf,
        .ecdsa_secp256r1_sha256,
        &invalid_signature,
    );
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidEncoding,
            client.provideHandshake(.handshake, cv),
        );
        try testing.expectEqual(Client.State.wait_certificate_verify, client.state());
        try expectFinishedRefused(&client);
    }
}

// RFC 8446 §4.4.4 — a bad Finished leaves the wait_finished phase unchanged and
// cannot be converted into a successful client Finished by repeated calls.
test "handshake core phases: rejected Finished is retry-safe" {
    var slots: [16]level.Output = undefined;
    var client = try clientAfterMessages(&slots, 3);
    defer client.deinit();
    var bad: [36]u8 = @splat(0);
    bad[0] = @backingInt(handshake.Type.finished);
    bad[3] = 32;
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidVerifyData,
            client.provideHandshake(.handshake, &bad),
        );
        try testing.expectEqual(Client.State.wait_finished, client.state());
        try expectFinishedRefused(&client);
    }
}

const Server = core.Server;

const ServerPair = struct {
    client: Client,
    server: Server,
};

var test_client_leaf_key_storage: [core.leaf_key_storage_len]u8 = undefined;
var test_server_leaf_key_storage: [core.leaf_key_storage_len]u8 = undefined;

const server_pair_psk: [32]u8 = @splat(0x42);

const ServerScenario = enum {
    plain,
    client_auth,
    optional_client_auth,
    early_data,
};

fn configureEarlyLookup(server: *Server, entry: *Server.PskEntry) void {
    server.usePskLookup(.{
        .context = entry,
        .lookup = struct {
            fn get(ctx: *anyopaque, query: *const Server.PskQuery, out: *Server.PskEntry) bool {
                if (!mem.eql(u8, query.identity, "tkt1")) return false;
                const configured: *Server.PskEntry = @ptrCast(@alignCast(ctx));
                out.* = configured.*;
                return true;
            }
        }.get,
    });
}

fn serverPair(
    client_slots: []level.Output,
    server_slots: []level.Output,
    scenario: ServerScenario,
) !ServerPair {
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();
    var client: Client = .init(client_slots, testPolicy());
    errdefer client.deinit();
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    var server: Server = .init(server_slots);
    errdefer server.deinit();
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    var shares: [core.peer_share_storage_len]u8 = undefined;
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&shares);
    const psk: []const u8 = &server_pair_psk;
    var psk_entry: Server.PskEntry = .init(psk, .aes_128_gcm_sha256);
    psk_entry.max_early_data_size = 1024;
    if (scenario == .early_data) configureEarlyLookup(&server, &psk_entry);
    var ch_buf: [2048]u8 = undefined;
    const ch = switch (scenario) {
        .early_data => try client.startEncodedWithPskEarlyData(
            &ch_buf,
            .zero,
            client_keys,
            null,
            &.{},
            psk,
            "tkt1",
            0,
        ),
        else => try client.startEncoded(&ch_buf, .zero, client_keys, null, &.{}, &.{}),
    };
    if (scenario == .early_data) try client.offerEarlyData(psk);
    if (scenario == .client_auth or scenario == .optional_client_auth) {
        var policy = testPolicy();
        policy.leaf_usage = .client_auth;
        if (scenario == .client_auth)
            try server.requireClientCertificate(policy)
        else
            try server.requestClientCertificate(policy);
    }
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    const parsed = try client_hello.parse(ch, .{});
    var sh_buf: [256]u8 = undefined;
    const sh = try server.sendServerHello(.zero, parsed.legacy_session_id, &sh_buf);
    // The factory's lookup context and share storage are stack-local; neither
    // may escape with the returned long-lived pair.
    server.psk_lookup = null;
    server.peer_share_storage = &.{};
    try client.provide(.plaintext, sh);
    while (server.next()) |_| {}
    while (client.next()) |_| {}
    var private_key: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer private_key.deinit();
    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, private_key.signer()),
        null,
        &flight_buf,
    );
    while (server.next()) |output| switch (output) {
        .message => |message| try client.provideHandshake(.handshake, message.bytes),
        else => {},
    };
    while (client.next()) |_| {}
    return .{ .client = client, .server = server };
}

fn collectClientFlight(client: *Client, out: []u8, messages: *[3][]const u8) !u8 {
    _ = try client.sendClientFinished(out);
    var count: u8 = 0;
    while (client.next()) |output| switch (output) {
        .message => |message| {
            assert(count < messages.len);
            messages[count] = message.bytes;
            count += 1;
        },
        else => {},
    };
    return count;
}

fn expectServerPhaseRetrySafe(server: *Server, expected: Server.State) !void {
    try testing.expectEqual(expected, server.state());
    try testing.expect(server.applicationSecrets() != null);
}

fn completeClientAuth(
    pair: *ServerPair,
    private_key: *signature.PrivateKey,
    start_index: u8,
) !void {
    pair.client.credentials = try .init(
        .{ .single = &fixtures.client_ecdsa_cert_der },
        private_key.signer(),
    );
    var out: [4096]u8 = undefined;
    var messages: [3][]const u8 = undefined;
    const count = try collectClientFlight(&pair.client, &out, &messages);
    for (messages[start_index..count]) |message|
        try pair.server.provideClientFlight(.handshake, message);
    try testing.expect(pair.server.isConnected());
}

// RFC 8446 §4.1.2, Appendix A.2 — malformed ClientHello input commits neither
// the selected suite nor a partial transcript, and a valid retry still works.
test "handshake core phases: rejected server ClientHello is retry-safe" {
    var client_slots: [16]level.Output = undefined;
    var ch_buf: [2048]u8 = undefined;
    var ch_len: u32 = 0;
    var client = try startClient(&client_slots, &ch_buf, &ch_len);
    defer client.deinit();
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    defer server.deinit();
    ch_buf[3] +%= 1;
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidHandshakeLength,
            server.provideClientHello(.plaintext, ch_buf[0..ch_len], .aes_128_gcm_sha256),
        );
        try testing.expectEqual(Server.State.wait_client_hello, server.state());
        try testing.expect(server.selectedSuite() == null);
    }
    ch_buf[3] -%= 1;
    try server.provideClientHello(.plaintext, ch_buf[0..ch_len], .aes_128_gcm_sha256);
    try testing.expectEqual(Server.State.wait_server_hello, server.state());
}

// RFC 8446 §4.1.4, §4.4.1 — rejected ClientHello2 leaves the isolated retry
// payload active and does not absorb a partial message into the HRR transcript.
test "handshake core phases: rejected server ClientHello2 is retry-safe" {
    if (!hrrOfferable()) return error.SkipZigTest;
    var keys: KeyPairs = try .init(try .generate());
    defer keys.secureZero();
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, testPolicy());
    defer client.deinit();
    client.offerHybrid(hrr_policy);
    var ch1_buf: [2048]u8 = undefined;
    const ch1 = try client.startEncoded(&ch1_buf, .zero, keys, null, &.{}, &.{});
    while (client.next()) |_| {}
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    defer server.deinit();
    var shares: [core.peer_share_storage_len]u8 = undefined;
    server.useKeypairs(keys);
    server.usePeerShareStorage(&shares);
    // The server must be willing to answer the group it retries to.
    try server.supportHybrid(&.{hrr_group});
    try server.provideClientHello(.plaintext, ch1, .aes_128_gcm_sha256);
    var hrr_buf: [256]u8 = undefined;
    const hrr = try server.sendHelloRetryRequest(hrr_group, "", &hrr_buf);
    _ = try client.acceptHelloRetryRequest(.plaintext, hrr);
    var ch2_buf: [2048]u8 = undefined;
    const ch2 = try client.sendClientHello2(hrr_group, .zero, keys, &ch2_buf);
    ch2_buf[3] +%= 1;
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidHandshakeLength,
            server.provideClientHello(.plaintext, ch2, .aes_128_gcm_sha256),
        );
        try testing.expectEqual(Server.State.wait_client_hello2, server.state());
    }
    ch2_buf[3] -%= 1;
    try server.provideClientHello(.plaintext, ch2, .aes_128_gcm_sha256);
    try testing.expectEqual(Server.State.wait_server_hello, server.state());
    const parsed = try client_hello.parse(ch2, .{});
    // The hybrid ServerHello carries a 1120-byte ML-KEM ciphertext.
    var sh_buf: [2048]u8 = undefined;
    const sh = try server.sendServerHello(.zero, parsed.legacy_session_id, &sh_buf);
    try client.provide(.plaintext, sh);
    try testing.expectEqualSlices(
        u8,
        client.handshakeSecrets().?.server[0..32],
        server.handshakeSecrets().?.server[0..32],
    );
}

// RFC 8446 §4.4.2 — a rejected client Certificate installs no leaf key and the
// same server can subsequently accept the complete authentic client flight.
test "handshake core phases: rejected server client Certificate is retry-safe" {
    var client_slots: [16]level.Output = undefined;
    var server_slots: [16]level.Output = undefined;
    var pair = try serverPair(&client_slots, &server_slots, .client_auth);
    defer pair.client.deinit();
    defer pair.server.deinit();
    var cert_buf: [2048]u8 = undefined;
    const cert = try certificate.encode(&cert_buf, &.{}, &.{&fixtures.client_ecdsa_cert_der});
    cert_buf[3] -%= 1;
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidHandshakeLength,
            pair.server.provideClientFlight(.handshake, cert),
        );
        try expectServerPhaseRetrySafe(&pair.server, .wait_client_flight);
    }
    cert_buf[3] +%= 1;
    try pair.server.provideClientFlight(.handshake, cert);
    try testing.expectEqual(Server.State.wait_client_verify, pair.server.state());
    var private_key: signature.PrivateKey = try .fromP256Scalar(
        fixtures.client_ecdsa_scalar[0..32],
    );
    defer private_key.deinit();
    try completeClientAuth(&pair, &private_key, 1);
}

// RFC 8446 §4.4.3 — a bad client CertificateVerify leaves the retained leaf in
// wait_client_verify; a later valid signature over the unchanged transcript wins.
test "handshake core phases: rejected server client CertificateVerify is retry-safe" {
    var client_slots: [16]level.Output = undefined;
    var server_slots: [16]level.Output = undefined;
    var pair = try serverPair(&client_slots, &server_slots, .client_auth);
    defer pair.client.deinit();
    defer pair.server.deinit();
    var cert_buf: [2048]u8 = undefined;
    const cert = try certificate.encode(&cert_buf, &.{}, &.{&fixtures.client_ecdsa_cert_der});
    try pair.server.provideClientFlight(.handshake, cert);
    var cv_buf: [128]u8 = undefined;
    const cv = try certificate.encodeCertificateVerify(
        &cv_buf,
        .ecdsa_secp256r1_sha256,
        &@as([64]u8, @splat(0)),
    );
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidEncoding,
            pair.server.provideClientFlight(.handshake, cv),
        );
        try expectServerPhaseRetrySafe(&pair.server, .wait_client_verify);
    }
    var private_key: signature.PrivateKey = try .fromP256Scalar(
        fixtures.client_ecdsa_scalar[0..32],
    );
    defer private_key.deinit();
    try completeClientAuth(&pair, &private_key, 1);
}

// #81 — the client leaf public key is public wire material in caller-lent
// storage; deinit while holding it must leave the caller's bytes alone.
test "handshake core phases: deinit leaves caller leaf key storage untouched" {
    @memset(&test_server_leaf_key_storage, 0xa5);
    var client_slots: [16]level.Output = undefined;
    var server_slots: [16]level.Output = undefined;
    var pair = try serverPair(&client_slots, &server_slots, .client_auth);
    defer pair.client.deinit();
    var cert_buf: [2048]u8 = undefined;
    const cert = try certificate.encode(&cert_buf, &.{}, &.{&fixtures.client_ecdsa_cert_der});
    try pair.server.provideClientFlight(.handshake, cert);
    try testing.expectEqual(Server.State.wait_client_verify, pair.server.state());
    const expected = test_server_leaf_key_storage;
    try testing.expect(!mem.allEqual(u8, &expected, 0xa5));
    pair.server.deinit();
    try testing.expectEqualSlices(u8, &expected, &test_server_leaf_key_storage);
}

// RFC 8446 §4.5 — malformed EndOfEarlyData neither closes the accepted early
// window nor advances the transcript to the client Finished phase.
test "handshake core phases: rejected server EndOfEarlyData is retry-safe" {
    var client_slots: [16]level.Output = undefined;
    var server_slots: [16]level.Output = undefined;
    var pair = try serverPair(&client_slots, &server_slots, .early_data);
    defer pair.client.deinit();
    defer pair.server.deinit();
    const malformed = [_]u8{ @backingInt(handshake.Type.end_of_early_data), 0, 0, 1, 0 };
    for (0..2) |_| {
        try testing.expectError(
            error.UnexpectedMessage,
            pair.server.provideClientFlight(.early, &malformed),
        );
        try expectServerPhaseRetrySafe(&pair.server, .wait_client_flight);
        try testing.expect(!pair.server.endOfEarlyDataReceived());
    }
    var out: [128]u8 = undefined;
    const eoed = try pair.client.sendEndOfEarlyData(&out);
    try pair.server.provideClientFlight(.early, eoed);
    try testing.expect(pair.server.endOfEarlyDataReceived());
    const fin = try pair.client.sendClientFinished(&out);
    try pair.server.provideClientFlight(.handshake, fin);
    try testing.expect(pair.server.isConnected());
}

// RFC 8446 §4.4.4 — a bad client Finished cannot consume application-level
// transitions or resumption-secret derivation, and a valid retry still connects.
test "handshake core phases: rejected server client Finished is retry-safe" {
    var client_slots: [16]level.Output = undefined;
    var server_slots: [16]level.Output = undefined;
    var pair = try serverPair(&client_slots, &server_slots, .plain);
    defer pair.client.deinit();
    defer pair.server.deinit();
    var bad: [36]u8 = @splat(0);
    bad[0] = @backingInt(handshake.Type.finished);
    bad[3] = 32;
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidVerifyData,
            pair.server.provideClientFlight(.handshake, &bad),
        );
        try expectServerPhaseRetrySafe(&pair.server, .wait_client_flight);
        try testing.expect(!pair.server.isConnected());
    }
    var out: [128]u8 = undefined;
    const fin = try pair.client.sendClientFinished(&out);
    try pair.server.provideClientFlight(.handshake, fin);
    try testing.expect(pair.server.isConnected());
}

// RFC 8446 §4.4.2 — optional client authentication accepts an empty
// Certificate, requires no CertificateVerify, and retains no leaf DER.
test "handshake core phases: optional client authentication accepts no certificate" {
    var client_slots: [16]level.Output = undefined;
    var server_slots: [16]level.Output = undefined;
    var pair = try serverPair(&client_slots, &server_slots, .optional_client_auth);
    defer pair.client.deinit();
    defer pair.server.deinit();
    var out: [2048]u8 = undefined;
    var messages: [3][]const u8 = undefined;
    const count = try collectClientFlight(&pair.client, &out, &messages);
    try testing.expectEqual(@as(u8, 2), count);
    for (messages[0..count]) |message|
        try pair.server.provideClientFlight(.handshake, message);
    try testing.expect(pair.server.isConnected());
    try testing.expect(pair.server.clientCertificateDer() == null);
}
