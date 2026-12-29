//! Leaf-fingerprint identity in both TLS roles, including PSK negative space.

const std = @import("std");
const crypto = std.crypto;
const mem = std.mem;
const testing = std.testing;

const fixtures = @import("fixtures");

const tls = @import("../root.zig");
const certificate = tls.certificate;
const ClientHandshake = tls.ClientHandshake;
const frame = tls.frame;
const ServerHandshake = tls.ServerHandshake;
const signature = tls.signature;

fn expectedFingerprint(der: []const u8) certificate.Fingerprint {
    var fingerprint: certificate.Fingerprint = undefined;
    crypto.hash.sha2.Sha256.hash(der, &fingerprint, .{});
    return fingerprint;
}

fn clientFinishedAfterServerFlight(
    client: *ClientHandshake,
    server: *ServerHandshake,
    client_out: []u8,
    server_out: []u8,
) ![]const u8 {
    const hello = try client.start(client_out);
    client.completeWrite();
    const server_hello = try server.acceptClientHello(hello, server_out);
    server.completeWrite();
    try client.processServerHello(server_hello[frame.header_len..]);

    const flight = (try server.sendServerFlight(server_out)).?;
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], client_out);
    const finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    return finished;
}

fn driveFullHandshake(
    client: *ClientHandshake,
    server: *ServerHandshake,
    client_out: []u8,
    server_out: []u8,
) !void {
    const finished = try clientFinishedAfterServerFlight(
        client,
        server,
        client_out,
        server_out,
    );
    try server.processClientFinished(client_out[0..finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
}

fn expectApplicationData(
    client: *ClientHandshake,
    server: *ServerHandshake,
    client_out: []u8,
    server_out: []u8,
) !void {
    const ping = try client.sendApplicationData("ping", client_out);
    client.completeWrite();
    try testing.expectEqualStrings("ping", try server.receiveApplicationData(
        client_out[0..ping.len],
    ));

    const pong = try server.sendApplicationData("pong", server_out);
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..pong.len], client_out);
    try testing.expectEqualStrings("pong", event.application_data);
}

// RFC 8446 §4.4.2-§4.4.4 — self-signed leaves authenticate in both roles with
// no CA bundle and no insecure override. The digest needs no DER retention buffer.
test "certificate identity: mutual self-signed fingerprints" {
    var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var server_leaf_key: [ServerHandshake.leaf_key_storage_len]u8 = undefined;
    var client_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.client_ecdsa_scalar[0..32],
    );
    defer client_signer.deinit();
    var server_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer server_signer.deinit();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
        .credentials = try .init(
            .init(&.{&fixtures.client_ecdsa_cert_der}),
            client_signer.signer(),
        ),
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            server_signer.signer(),
        ) },
        .client_auth = .required,
        .client_certificate_identity = .leaf_fingerprint,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
        .leaf_key_storage = &server_leaf_key,
    });
    defer server.deinit();

    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        client.peerCertificateFingerprint(),
    );
    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        server.clientCertificateFingerprint(),
    );
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    try driveFullHandshake(&client, &server, &client_out, &server_out);

    try testing.expectEqual(
        expectedFingerprint(&fixtures.server_ecdsa_cert_der),
        client.peerCertificateFingerprint().?,
    );
    try testing.expectEqual(
        expectedFingerprint(&fixtures.client_ecdsa_cert_der),
        server.clientCertificateFingerprint().?,
    );
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
    try expectApplicationData(&client, &server, &client_out, &server_out);
}

fn expectServerFingerprint(der: []const u8) !certificate.Fingerprint {
    var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer signer.deinit();
    try signer.pairsWith(der);

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{der}),
            signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    try driveFullHandshake(&client, &server, &client_out, &server_out);
    const actual = client.peerCertificateFingerprint().?;
    try testing.expectEqual(expectedFingerprint(der), actual);
    return actual;
}

// RFC 5280 §4.1 and RFC 8446 §4.4.3 — identity covers the complete DER leaf,
// not only its public key. These two fixture certificates share one P-256 key.
test "certificate identity: two certificates for one key are distinct" {
    const dns = try expectServerFingerprint(&fixtures.server_ecdsa_cert_der);
    const ip = try expectServerFingerprint(&fixtures.server_ecdsa_ip_cert_der);
    try testing.expect(!mem.eql(u8, &dns, &ip));
}

// RFC 8446 §4.4.2.4 — required client authentication rejects an empty client
// Certificate under fingerprint policy and exposes no client identity.
test "certificate identity: required client certificate is mandatory" {
    var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var server_leaf_key: [ServerHandshake.leaf_key_storage_len]u8 = undefined;
    var server_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer server_signer.deinit();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            server_signer.signer(),
        ) },
        .client_auth = .required,
        .client_certificate_identity = .leaf_fingerprint,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
        .leaf_key_storage = &server_leaf_key,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    const finished = try clientFinishedAfterServerFlight(
        &client,
        &server,
        &client_out,
        &server_out,
    );
    try testing.expectError(
        error.ClientCertificateRequired,
        server.processClientFinished(client_out[0..finished.len]),
    );
    try testing.expect(!server.isConnected());
    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        server.clientCertificateFingerprint(),
    );
}

// RFC 8446 §4.4.2.4 — an empty server Certificate is invalid in either parser.
test "certificate identity: empty server Certificate is rejected" {
    var message_buffer: [64]u8 = undefined;
    const message = try certificate.encode(&message_buffer, &.{}, &.{});
    var policy: certificate.Policy = .init;
    policy.identity = .leaf_fingerprint;
    try testing.expectError(error.EmptyCertificateList, certificate.parse(message, policy));
    try testing.expectError(
        error.EmptyCertificateList,
        certificate.parseClientChain(message, &.{}, policy),
    );
}

// RFC 8446 §4.4.3 — fingerprint policy still verifies the server's
// CertificateVerify against the leaf key before exposing an identity.
test "certificate identity: invalid server CertificateVerify is rejected" {
    var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    const wrong_scalar: [32]u8 = @splat(0x42);
    var wrong_signer: signature.PrivateKey = try .fromP256Scalar(&wrong_scalar);
    defer wrong_signer.deinit();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            wrong_signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    try testing.expectError(
        error.SignatureVerificationFailed,
        clientFinishedAfterServerFlight(&client, &server, &client_out, &server_out),
    );
    try testing.expect(!client.isConnected());
    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        client.peerCertificateFingerprint(),
    );
}

// RFC 8446 §4.4.3 — fingerprint policy still verifies the client's
// CertificateVerify against the leaf key before exposing an identity.
test "certificate identity: invalid client CertificateVerify is rejected" {
    var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var server_leaf_key: [ServerHandshake.leaf_key_storage_len]u8 = undefined;
    const wrong_scalar: [32]u8 = @splat(0x42);
    var wrong_client_signer: signature.PrivateKey = try .fromP256Scalar(&wrong_scalar);
    defer wrong_client_signer.deinit();
    var server_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer server_signer.deinit();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
        .credentials = try .init(
            .init(&.{&fixtures.client_ecdsa_cert_der}),
            wrong_client_signer.signer(),
        ),
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            server_signer.signer(),
        ) },
        .client_auth = .required,
        .client_certificate_identity = .leaf_fingerprint,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
        .leaf_key_storage = &server_leaf_key,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    const finished = try clientFinishedAfterServerFlight(
        &client,
        &server,
        &client_out,
        &server_out,
    );
    try testing.expectError(
        error.SignatureVerificationFailed,
        server.processClientFinished(client_out[0..finished.len]),
    );
    try testing.expect(!server.isConnected());
    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        server.clientCertificateFingerprint(),
    );
}

// RFC 8446 §4.4.2 and service-mux-01 §3.2 — an unauthorized workload URI SAN
// aborts during Certificate with bad_certificate, not after connection.
test "certificate identity: unauthorized workload URI SAN aborts the handshake" {
    const WorkloadPolicy = struct {
        fn verify(
            _: ?*anyopaque,
            parsed: *const tls.Certificate.Parsed,
        ) certificate.LeafAuthorization {
            const uri = parsed.singleUriSan() catch return .rejected;
            return if (tls.Certificate.matchWorkloadUriPrefix(uri, "spiffe://example.org/ns/prod"))
                .authorized
            else
                .rejected;
        }
    };
    var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var server_leaf_key: [ServerHandshake.leaf_key_storage_len]u8 = undefined;
    var client_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.client_ecdsa_scalar[0..32],
    );
    defer client_signer.deinit();
    var server_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer server_signer.deinit();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
        .credentials = try .init(
            .init(&.{&fixtures.client_ecdsa_cert_der}),
            client_signer.signer(),
        ),
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            server_signer.signer(),
        ) },
        .client_auth = .required,
        .client_certificate_identity = .leaf_fingerprint,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
        .leaf_key_storage = &server_leaf_key,
    });
    defer server.deinit();
    const workload_policy: certificate.LeafPolicy = .{
        .context = null,
        .verify = WorkloadPolicy.verify,
    };
    server.core.client_auth.verification.verify_leaf = &workload_policy;

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    const finished = try clientFinishedAfterServerFlight(
        &client,
        &server,
        &client_out,
        &server_out,
    );
    try testing.expectError(
        error.CertificateLeafPolicyRejected,
        server.processClientFinished(client_out[0..finished.len]),
    );
    try testing.expect(!server.isConnected());
    try testing.expectEqual(@as(?[]const u8, null), server.peerLeafDer());
    try testing.expectEqual(
        tls.alert.Description.bad_certificate,
        tls.alert.alertForError(error.CertificateLeafPolicyRejected).?,
    );
}

// RFC 8446 §4.4.2.2 and RFC 5280 §6.1 — omitting the new policy field keeps
// CA path validation mandatory in both roles.
test "certificate identity: default CA policy is unchanged" {
    var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var server_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer server_signer.deinit();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            server_signer.signer(),
        ) },
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    try testing.expectError(
        error.MissingTrustAnchor,
        clientFinishedAfterServerFlight(&client, &server, &client_out, &server_out),
    );
    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        client.peerCertificateFingerprint(),
    );
}

// RFC 8446 §4.4.2.2 and RFC 5280 §6.1 — the server's default client-auth
// policy also requires a CA path when the field is omitted.
test "certificate identity: default client CA policy is unchanged" {
    var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var server_leaf_key: [ServerHandshake.leaf_key_storage_len]u8 = undefined;
    var client_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.client_ecdsa_scalar[0..32],
    );
    defer client_signer.deinit();
    var server_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer server_signer.deinit();

    var client: ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
        .credentials = try .init(
            .init(&.{&fixtures.client_ecdsa_cert_der}),
            client_signer.signer(),
        ),
    });
    defer client.deinit();
    var server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            server_signer.signer(),
        ) },
        .client_auth = .required,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
        .leaf_key_storage = &server_leaf_key,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    const finished = try clientFinishedAfterServerFlight(
        &client,
        &server,
        &client_out,
        &server_out,
    );
    try testing.expectError(
        error.MissingTrustAnchor,
        server.processClientFinished(client_out[0..finished.len]),
    );
    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        server.clientCertificateFingerprint(),
    );
}

const TicketLookup = struct {
    identity: []const u8,
    psk: []const u8,
    cipher_suite: tls.CipherSuite,
    kind: tls.hkdf.PskKind,

    fn get(
        context: *anyopaque,
        query: *const ServerHandshake.PskQuery,
        out: *ServerHandshake.PskEntry,
    ) bool {
        const self: *TicketLookup = @ptrCast(@alignCast(context));
        if (!mem.eql(u8, query.identity, self.identity)) return false;
        out.* = .init(self.psk, self.cipher_suite);
        out.kind = self.kind;
        return true;
    }

    fn lookup(self: *TicketLookup) ServerHandshake.PskLookup {
        return .{ .context = self, .lookup = get };
    }
};

const PskScenario = enum { external, resumption };

fn drivePskHandshake(
    client: *ClientHandshake,
    server: *ServerHandshake,
    offer: ClientHandshake.PskStart,
    scenario: PskScenario,
    client_out: []u8,
    server_out: []u8,
) !void {
    const hello = try client.startWithPsk(client_out, offer);
    client.completeWrite();
    const server_hello = try server.acceptClientHello(hello, server_out);
    server.completeWrite();
    try testing.expect(server.core.selectedPsk() != null);
    try client.processServerHello(server_hello[frame.header_len..]);

    const flight = (try server.sendServerFlight(server_out)).?;
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], client_out);
    const finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..finished.len]);

    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expectEqual(scenario == .resumption, client.isResumed());
    try testing.expectEqual(scenario == .resumption, server.isResumed());
    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        client.peerCertificateFingerprint(),
    );
    try testing.expectEqual(
        @as(?certificate.Fingerprint, null),
        server.clientCertificateFingerprint(),
    );
    try testing.expectEqual(@as(usize, 0), client.peerCertificateChain().len);
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
}

// RFC 8446 §2.2, §4.2.11, §4.4.2 — PSK authentication sends no Certificate.
// Neither role can acquire a leaf identity without fresh certificate proof.
test "certificate identity: external PSK has no leaf identity" {
    const identity = "fingerprint-external-psk";
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
    });
    defer client.deinit();
    var lookup: TicketLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
        .kind = .external,
    };
    var server: ServerHandshake = .init(.{
        .psk_lookup = lookup.lookup(),
        .client_certificate_identity = .leaf_fingerprint,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    try drivePskHandshake(&client, &server, .{ .external = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    } }, .external, &client_out, &server_out);
}

// RFC 8446 §2.2, §4.6.1 — a ticket resumption also sends no Certificate, even
// when the original connection authenticated both self-signed leaves.
test "certificate identity: resumption does not inherit leaf identities" {
    var initial_client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var initial_server_leaf_key: [ServerHandshake.leaf_key_storage_len]u8 = undefined;
    var initial_client_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.client_ecdsa_scalar[0..32],
    );
    defer initial_client_signer.deinit();
    var initial_server_signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer initial_server_signer.deinit();

    var initial_client: ClientHandshake = .init(.{
        .leaf_key_storage = &initial_client_leaf_key,
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
        .credentials = try .init(
            .init(&.{&fixtures.client_ecdsa_cert_der}),
            initial_client_signer.signer(),
        ),
    });
    defer initial_client.deinit();
    var initial_server: ServerHandshake = .init(.{
        .credentials = .{ .single = try .init(
            .init(&.{&fixtures.server_ecdsa_cert_der}),
            initial_server_signer.signer(),
        ) },
        .client_auth = .required,
        .client_certificate_identity = .leaf_fingerprint,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
        .leaf_key_storage = &initial_server_leaf_key,
    });
    defer initial_server.deinit();

    var initial_client_out: [4096]u8 = undefined;
    var initial_server_out: [4096]u8 = undefined;
    try driveFullHandshake(
        &initial_client,
        &initial_server,
        &initial_client_out,
        &initial_server_out,
    );
    try testing.expect(initial_client.peerCertificateFingerprint() != null);
    try testing.expect(initial_server.clientCertificateFingerprint() != null);

    var prepared = try initial_server.deriveTicketPsk();
    defer prepared.secureZero();
    const ticket_record = try initial_server.sendNewSessionTicket(&prepared, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 0,
        .ticket = "fingerprint-resumption",
    }, &initial_server_out);
    initial_server.completeWrite();
    const ticket_event = try initial_client.handleRecord(
        initial_server_out[0..ticket_record.len],
        &initial_client_out,
    );
    const new_ticket = switch (ticket_event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    var session = try initial_client.deriveSessionTicket(new_ticket);
    defer session.secureZero();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(try .generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .certificate_identity = .leaf_fingerprint,
    });
    defer client.deinit();
    var lookup: TicketLookup = .{
        .identity = session.identity.constSlice(),
        .psk = session.psk.constSlice(),
        .cipher_suite = session.cipher_suite,
        .kind = .resumption,
    };
    var server: ServerHandshake = .init(.{
        .psk_lookup = lookup.lookup(),
        .client_certificate_identity = .leaf_fingerprint,
    }, .{
        .keypairs = try .init(try .generate()),
        .random = .zero,
    });
    defer server.deinit();

    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    try drivePskHandshake(&client, &server, .{ .resumption = .{
        .ticket = &session,
        .age_ms = 0,
    } }, .resumption, &client_out, &server_out);
}
