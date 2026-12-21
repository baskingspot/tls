//! Ed25519 credential and handshake coverage shared by native and libcrypto.

const std = @import("std");
const testing = std.testing;

const fixtures = @import("fixtures");

const tls = @import("../root.zig");

const Loader = enum { pem_auto, der_auto, seed };

fn loadEd25519Key(loader: Loader) !tls.signature.PrivateKey {
    return switch (loader) {
        .pem_auto => .fromPemAuto(fixtures.ed25519_key_pem),
        .der_auto => .fromDerAuto(&fixtures.native_ed25519_pkcs8_der),
        .seed => .fromEd25519Seed(&fixtures.ed25519_seed),
    };
}

/// RFC 8446 §4.2.3, §4.4.3 and RFC 8032 — every Ed25519 loader produces a
/// credential whose CertificateVerify signature completes a full handshake.
fn expectEd25519Handshake(loader: Loader) !void {
    const client_keypair: tls.x25519.KeyPair = try .generateDeterministic(.init(@splat(0x61)));
    const server_keypair: tls.x25519.KeyPair = try .generateDeterministic(.init(@splat(0x62)));
    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var client: tls.ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ed25519.server.test",
        .now_sec = 1_796_300_000,
        .random = .zero,
        .insecure_no_chain_anchor = true,
        .leaf_key_storage = &leaf_key_storage,
    });
    defer client.deinit();

    var signer = try loadEd25519Key(loader);
    defer signer.deinit();
    try signer.pairsWith(&fixtures.ed25519_cert_der);
    var server: tls.ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.ed25519_cert_der}),
            signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(server_keypair),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    const client_hello = try client.start(&client_out);
    client.completeWrite();
    const server_hello = try server.acceptClientHello(client_hello, &server_out);
    try client.processServerHello(server_hello[tls.frame.header_len..]);

    const flight = (try server.sendServerFlight(&server_out)).?;
    server.completeWrite();
    const finished = switch (try client.handleRecord(server_out[0..flight.len], &client_out)) {
        .write => |bytes| bytes,
        else => return error.UnexpectedClientEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());

    const ping = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..ping.len]),
    );
    const pong = try server.sendApplicationData("pong", &server_out);
    const event = try client.handleRecord(server_out[0..pong.len], &client_out);
    try testing.expectEqualStrings("pong", event.application_data);
}

test "Ed25519 in-memory handshake accepts PEM, DER, and seed credentials" {
    if (tls.capabilities.approved_only) return error.SkipZigTest;
    for ([_]Loader{ .pem_auto, .der_auto, .seed }) |loader| {
        try expectEd25519Handshake(loader);
    }
}
