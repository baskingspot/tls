//! Post-error invariance for the phase-isolated handshake core (#242).

const std = @import("std");
const testing = std.testing;

const certificate = @import("../certificate.zig");
const core = @import("../handshake_core.zig");
const encrypted_extensions = @import("../encrypted_extensions.zig");
const fixtures = @import("fixtures");
const handshake = @import("../handshake.zig");
const level = @import("../level.zig");
const server_hello = @import("../server_hello.zig");
const signature = @import("../signature.zig");
const x25519 = @import("../x25519.zig");

const Client = core.Client;
const KeyPairs = @import("../handshake_key_pairs.zig").KeyPairs;

fn testPolicy() certificate.Policy {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    return policy;
}

fn startClient(slots: []level.Output, ch_out: []u8, ch_len: *u32) !Client {
    var keypairs: KeyPairs = try .init(.generate());
    defer keypairs.secureZero();
    var client: Client = .init(slots, testPolicy());
    errdefer client.deinit();
    const ch = try client.startEncoded(ch_out, .zero, keypairs, null, &.{}, &.{});
    ch_len.* = @intCast(ch.len);
    while (client.next()) |_| {}
    return client;
}

fn clientAfterMessages(slots: []level.Output, wanted: u8) !Client {
    var ch_buf: [2048]u8 = undefined;
    var ch_len: u32 = 0;
    var client = try startClient(slots, &ch_buf, &ch_len);
    errdefer client.deinit();
    var server_keys: KeyPairs = try .init(.generate());
    defer server_keys.secureZero();
    var server_slots: [16]level.Output = undefined;
    var server: core.Server = .init(&server_slots);
    defer server.deinit();
    var shares: [core.peer_share_storage_len]u8 = undefined;
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&shares);
    try server.provideClientHello(.plaintext, ch_buf[0..ch_len], .aes_128_gcm_sha256);

    const share: server_hello.KeyShare = .{ .x25519 = server_keys.x25519.public_key };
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
    var private_key = try signature.PrivateKey.fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer private_key.deinit();
    var flight_buf: [2048]u8 = undefined;
    const credentials: core.Credentials = .{
        .chain = .{ .single = &fixtures.server_ecdsa_cert_der },
        .signer = private_key.signer(),
    };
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
    const server_key: x25519.KeyPair = .generate();
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encode(
        &sh_buf,
        @splat(0x42),
        &.{},
        .aes_128_gcm_sha256,
        server_key.public_key,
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
        .secp256r1,
    );
    hrr_buf[3] +%= 1;
    for (0..2) |_| {
        try testing.expectError(
            error.InvalidHandshakeLength,
            client.acceptHelloRetryRequest(.plaintext, hrr),
        );
        try testing.expectEqual(Client.State.wait_server_hello, client.state());
        var out: [2048]u8 = undefined;
        var keys: KeyPairs = try .init(.generate());
        defer keys.secureZero();
        try testing.expectError(
            error.UnexpectedMessage,
            client.sendClientHello2(.secp256r1, .zero, keys, &out),
        );
    }
    hrr_buf[3] -%= 1;
    _ = try client.acceptHelloRetryRequest(.plaintext, hrr);
    try testing.expectEqual(Client.State.wait_client_hello2, client.state());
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
    const valid = try encrypted_extensions.encode(&ee_buf, null, false);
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
            error.SignatureVerificationFailed,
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
