//! In-memory TLS 1.3 client/server handshake.
//!
//! Both engines run in the same process, connected by buffer passing (no TCP,
//! no OpenSSL). This is the simplest end-to-end proof: it exercises the full
//! server-authenticated 1-RTT handshake plus an application-data round trip
//! using only stack buffers and existing test fixtures.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const fixtures = @import("fixtures");
const tls = @import("tls");

const cert_der: []const u8 = &fixtures.server_cert_der;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    // Load the server's signing key from the same PKCS#8 PEM file a server uses.
    const key_pem = try Io.Dir.cwd().readFileAlloc(
        io,
        "tests/fixtures/server.key",
        arena,
        .limited(1 << 20),
    );
    var signer: tls.signature.PrivateKey = try .fromPemAuto(key_pem);
    defer signer.deinit();
    try signer.pairsWith(cert_der);

    // The explicit PEM and DER entry points construct the same credential.
    var pem_signer: tls.signature.PrivateKey = try .fromPem(
        .ecdsa_secp256r1_sha256,
        key_pem,
    );
    defer pem_signer.deinit();
    try pem_signer.pairsWith(cert_der);
    var der_signer: tls.signature.PrivateKey = try .fromDer(
        .ecdsa_secp256r1_sha256,
        &fixtures.native_p256_pkcs8_der,
    );
    defer der_signer.deinit();
    try der_signer.pairsWith(cert_der);

    const signer_api = signer.signer();

    // Fresh ephemeral X25519 keypairs for client and server.
    const client_keypair: tls.x25519.KeyPair = try .generate();
    const server_keypair: tls.x25519.KeyPair = try .generate();

    var client_random: tls.Random = undefined;
    io.random(&client_random.data);
    var server_random: tls.Random = undefined;
    io.random(&server_random.data);

    // ── Client setup ────────────────────────
    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var client: tls.ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "test.local",
        .now_sec = 0,
        .random = client_random,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = &.{"h2"},
        .leaf_key_storage = &leaf_key_storage,
    });
    defer client.deinit();

    // ── Server setup ────────────────────────
    var server: tls.ServerHandshake = .init(
        .{
            .alpn_protocols = &.{"h2"},
            .credentials = .{ .single = try .init(.init(&.{cert_der}), signer_api) },
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = server_random,
        },
    );
    defer server.deinit();

    // Caller-owned buffers. The engine never allocates; we provide all storage.
    var client_out: tls.ClientHandshake.OutBuffer = .empty;
    var server_out: tls.ServerHandshake.OutBuffer = .empty;
    var flight: tls.ServerHandshake.FlightBuffer = .empty;

    // 1. ClientHello — client emits its first flight.
    const ch_record = try client.start(&client_out.buffer);
    client.completeWrite();
    print("[client] ClientHello sent → state={s}\n", .{@tagName(client.state())});

    // 2. ServerHello — server consumes ClientHello and emits ServerHello.
    const sh_record = try server.acceptClientHello(ch_record, &server_out.buffer);
    server.completeWrite();
    print("[server] ServerHello sent → state={s}\n", .{@tagName(server.state())});

    // 3. Client installs handshake keys from ServerHello.
    try client.processServerHello(sh_record[tls.frame.header_len..]);
    print("[client] handshake keys installed → state={s}\n", .{@tagName(client.state())});

    // 4. Server sends authenticated flight: EE + Cert + CertificateVerify + Finished.
    const flight_record = (try server.sendServerFlightBuffered(&flight)).?;
    print("[server] authenticated flight sent → state={s}\n", .{@tagName(server.state())});

    // 5. Client processes the encrypted flight and auto-emits its Finished.
    const client_event = try client.handleRecord(flight_record, &client_out.buffer);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client_out.resize(@intCast(client_finished_record.len));
    client.completeWrite();
    print("[client] Finished sent → state={s}\n", .{@tagName(client.state())});

    // 6. Server verifies client Finished and reaches connected.
    server.completeWrite();
    try server.processClientFinished(client_out.slice());
    print("[server] client Finished verified → state={s}\n", .{@tagName(server.state())});

    // ── Verify handshake completed ───────────────────
    assert(client.isConnected());
    assert(server.isConnected());
    assert(mem.eql(u8, client.selectedAlpnProtocol().?, "h2"));
    assert(mem.eql(u8, server.selectedAlpnProtocol().?, "h2"));
    print("\n=== handshake complete (ALPN={s}) ===\n\n", .{client.selectedAlpnProtocol().?});

    // 7. Application-data round trip.
    const ping = try client.sendApplicationData("ping", &client_out.buffer);
    client_out.resize(@intCast(ping.len));
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out.slice()),
    );
    print("[app]    client → server: ping\n", .{});

    const pong = try server.sendApplicationData("pong", &server_out.buffer);
    server.completeWrite();
    const ev = try client.handleRecord(pong, &client_out.buffer);
    try testing.expectEqualStrings("pong", ev.application_data);
    print("[app]    server → client: pong\n", .{});

    print("\n=== in-memory handshake OK ===\n", .{});
}
