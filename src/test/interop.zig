const std = @import("std");
const assert = std.debug.assert;
const heap = std.heap;
const Io = std.Io;
const path = Io.Dir.path;
const IpAddress = Io.net.IpAddress;
const Server = Io.net.Server;
const Stream = Io.net.Stream;
const mem = std.mem;
const Allocator = mem.Allocator;
const Child = std.process.Child;
const testing = std.testing;

const entropy = @import("crypto").entropy;
const fixtures = @import("fixtures");

const tls = @import("../root.zig");

test {
    _ = @import("ed25519_handshake.zig");
}

const host = "127.0.0.1";
const alpn_protocol = "http/1.1";
const response = "HTTP/1.0 200 OK\r\nContent-Length: 5\r\n\r\nhello";

const server_cert_der: []const u8 = &fixtures.server_ecdsa_cert_der;
const server_scalar: []const u8 = &fixtures.server_ecdsa_scalar;

fn opensslSuiteName(suite: tls.CipherSuite) []const u8 {
    return switch (suite) {
        .aes_128_gcm_sha256 => "TLS_AES_128_GCM_SHA256",
        .aes_256_gcm_sha384 => "TLS_AES_256_GCM_SHA384",
        .chacha20_poly1305_sha256 => "TLS_CHACHA20_POLY1305_SHA256",
    };
}

/// The suites this build actually advertises, so an approved-only build
/// interoperates against AES-GCM alone instead of failing on ChaCha20.
const client_suites = blk: {
    const advertised = tls.capabilities.cipher_suites;
    var names: [advertised.len][]const u8 = undefined;
    for (advertised, 0..) |suite, i| names[i] = opensslSuiteName(suite);
    break :blk names;
};

const ServerSuite = struct {
    openssl_name: []const u8,
    tls_suite: tls.CipherSuite,
};

const server_suites = blk: {
    const advertised = tls.capabilities.cipher_suites;
    var suites: [advertised.len]ServerSuite = undefined;
    for (advertised, 0..) |suite, i| suites[i] = .{
        .openssl_name = opensslSuiteName(suite),
        .tls_suite = suite,
    };
    break :blk suites;
};

const InteropGroup = struct {
    openssl_name: []const u8,
    tls_group: tls.kex.NamedGroup,
};

const p384_group: InteropGroup = .{
    .openssl_name = "P-384",
    .tls_group = .secp384r1,
};

const hybrid_groups = [_]InteropGroup{
    .{ .openssl_name = "X25519MLKEM768", .tls_group = .x25519_mlkem768 },
    .{ .openssl_name = "SecP256r1MLKEM768", .tls_group = .secp256r1_mlkem768 },
    .{ .openssl_name = "SecP384r1MLKEM1024", .tls_group = .secp384r1_mlkem1024 },
};

const standalone_kem_groups = [_]InteropGroup{
    .{ .openssl_name = "MLKEM768", .tls_group = .mlkem768 },
    .{ .openssl_name = "MLKEM1024", .tls_group = .mlkem1024 },
};

/// A listening socket the test owns, not the server thread.
///
/// The thread exists to run `accept` and `serve`; the caller owns the
/// listener so it can wake a thread stuck in `accept` after the peer failed.
/// Without that, a failed `openssl s_client` leaves the thread blocked in
/// `accept` on its only socket, `join` never returns, and the test hangs with
/// no CPU use (#141).
///
/// The wake-up is a loopback connection to the listener, which is the one
/// mechanism that works on every target: closing the fd from another thread
/// does not interrupt `accept` on Linux, and `shutdown` on a listening socket
/// is not portable.
const Listener = struct {
    server: Server,
    /// The kernel-assigned port, so parallel test runs cannot collide.
    port: u16,

    fn init() !Listener {
        const addr: IpAddress = try .parse(host, 0);
        const server = try addr.listen(testing.io, .{ .reuse_address = true });
        return .{ .server = server, .port = server.socket.address.getPort() };
    }

    /// Releases a thread blocked in `accept`. The connection is accepted and
    /// closed at once, so the server sees `error.ClientClosed` from `serve`
    /// and returns. Idempotent, and a no-op once the peer connected and the
    /// thread returned.
    fn cancel(listener: *const Listener) void {
        const addr: IpAddress = .{ .ip4 = .loopback(listener.port) };
        const stream = addr.connect(testing.io, .{ .mode = .stream }) catch return;
        stream.close(testing.io);
    }

    fn deinit(listener: *Listener) void {
        listener.server.deinit(testing.io);
        listener.* = undefined;
    }
};

test "OpenSSL s_server interoperates with tls client" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });

    try genCert(cert_path, key_path);

    for (client_suites) |suite| try runClientSuite(arena, cert_path, key_path, suite);
}

// RFC 10024 §2 — the shipped default policy, with no explicit group anywhere,
// negotiates X25519MLKEM768 against OpenSSL.
test "OpenSSL s_server negotiates the default hybrid policy" {
    if (!tls.capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;

    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });
    try genCert(cert_path, key_path);

    const port = try freePort();
    var server = try startServer(arena, cert_path, key_path, "TLS_AES_128_GCM_SHA256", port);
    defer killChild(&server);
    const stream = try connectWithRetry(port);
    defer stream.close(testing.io);
    try clientInteropConfigured(stream, null, null, .{}, .shipped_default);
}

// RFC 8449 §4 — offer a 512-byte record_size_limit to OpenSSL s_server and
// assert the state actually negotiated. OpenSSL 3.5.x does not answer the
// extension, so no limit is agreed and the client keeps its default; if a
// future OpenSSL answers it, the negotiated limits and protected record sizes
// must reflect the offer. This test does not claim OpenSSL honors the offer.
test "OpenSSL s_server record_size_limit: assert actual negotiated state" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });
    try genCert(cert_path, key_path);

    const port = try freePort();
    var server = try startServer(
        arena,
        cert_path,
        key_path,
        "TLS_AES_128_GCM_SHA256",
        port,
    );
    defer killChild(&server);
    const stream = try connectWithRetry(port);
    defer stream.close(testing.io);
    try clientInteropWithCertificatePolicy(stream, null, null, .{
        .record_size_limit = 512,
    });
}

// RFC 8446 §4.2.8.2, §7.4 — OpenSSL independently validates the tls
// secp384r1 ClientHello share and derives matching handshake/traffic keys.
test "OpenSSL s_server interoperates with tls P-384 client" {
    if (!tls.capabilities.supportsGroup(.client, .secp384r1)) return error.SkipZigTest;

    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });
    try genCert(cert_path, key_path);

    try runClientGroup(arena, cert_path, key_path, p384_group);
}

// RFC 10024 §4 — OpenSSL independently validates every tls client hybrid
// share layout and derives matching ECDHE + ML-KEM traffic keys.
test "OpenSSL s_server interoperates with tls RFC 10024 client groups" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });
    try genCert(cert_path, key_path);

    var tested = false;
    for (hybrid_groups) |group| {
        if (!tls.capabilities.supportsHybridGroup(.client, group.tls_group)) continue;
        tested = true;
        try runClientGroup(arena, cert_path, key_path, group);
    }
    if (!tested) return error.SkipZigTest;
}

// draft-ietf-tls-mlkem §4.1-§4.2 — OpenSSL independently validates each
// standalone client encapsulation key and derives matching traffic keys.
test "OpenSSL s_server interoperates with tls standalone ML-KEM client groups" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });
    try genCert(cert_path, key_path);

    var tested = false;
    for (standalone_kem_groups) |group| {
        if (!tls.capabilities.supportsKemGroup(.client, group.tls_group)) continue;
        if (!try opensslSupportsGroup(group)) continue;
        tested = true;
        try runClientGroup(arena, cert_path, key_path, group);
    }
    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.1.4, §4.2.8 — advertising a hybrid group without its initial
// share forces OpenSSL to select that group through HelloRetryRequest.
test "OpenSSL s_server forces tls client through hybrid HelloRetryRequest" {
    if (!tls.capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;

    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });
    try genCert(cert_path, key_path);

    try runClientForcedHrr(arena, cert_path, key_path);
}

// RFC 8446 §4.6.1, §4.2.11 — tls client resumes with openssl s_server:
// connection 1 completes a full handshake and captures the NewSessionTicket
// the server issues; connection 2 offers that ticket (startWithPsk) and the
// server resumes with the PSK.
test "tls client resumes with OpenSSL s_server (PSK resumption)" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });
    try genCert(cert_path, key_path);

    try runResumptionInterop(arena, cert_path, key_path);
}

// RFC 8446 §4.2.10, §4.5, §7.1 — tls client sends 0-RTT early data to
// openssl s_server. Connection 1 captures an NST with early_data; connection
// 2 offers the ticket with early_data, sends 0-RTT data, then completes the
// handshake (EndOfEarlyData + Finished). The server accepts the 0-RTT data
// and responds to the GET request. See PRODUCTION_READINESS.md for status.
test "tls client sends 0-RTT early data to OpenSSL s_server" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "key.pem" });
    try genCert(cert_path, key_path);

    try runEarlyDataInterop(arena, cert_path, key_path);
}

test "OpenSSL s_client interoperates with tls server" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    for (server_suites) |suite| try runServerSuite(arena, suite);
}

// RFC 8446 §7.5 and RFC 9266 §2 — OpenSSL SSL_export_keying_material and the
// tls server derive identical channel bindings on every advertised suite.
test "OpenSSL s_client RFC 9266 exporter matches tls server" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    for (server_suites) |suite| try runServerExporterSuite(arena, suite);
}

// RFC 10024 §2 — a server with no explicit group configuration answers the
// hybrid share OpenSSL s_client sends by default.
test "tls server answers the default policy against OpenSSL s_client" {
    if (!tls.capabilities.supportsHybridGroup(.server, .x25519_mlkem768))
        return error.SkipZigTest;

    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var listener: Listener = try .init();
    defer listener.deinit();

    var args: ServerArgs = .{
        .suite = .aes_128_gcm_sha256,
        .source = .shipped_default,
    };
    const thread: std.Thread = try .spawn(.{}, serverThread, .{ &listener, &args });
    const peer = driveSinglePeer(arena, &.{"openssl"}, "TLS_AES_128_GCM_SHA256", listener.port);
    listener.cancel();
    thread.join();
    const outcome = try peer;

    if (args.failure) |err| if (err != error.ClientClosed) return err;
    if (!outcome.exited_ok) return error.OpenSslClientFailed;
    try testing.expectEqual(.x25519_mlkem768, args.negotiated_group.?);
}

// RFC 8446 §4.2.3, §4.4.3 and RFC 8032 — OpenSSL verifies the tls client's
// Ed25519 CertificateVerify while presenting the matching leaf certificate.
test "OpenSSL s_server with Ed25519 interoperates with tls client" {
    if (tls.capabilities.approved_only) return error.SkipZigTest;
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "ed25519-cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "ed25519-key.pem" });
    try writeCertPem(arena, cert_path, &fixtures.ed25519_cert_der);
    try writeKeyPem(key_path, fixtures.ed25519_key_pem);

    const port = try freePort();
    var server = try startServer(
        arena,
        cert_path,
        key_path,
        "TLS_AES_128_GCM_SHA256",
        port,
    );
    defer killChild(&server);
    const stream = try connectWithRetry(port);
    defer stream.close(testing.io);
    try clientInteropWithCertificatePolicy(stream, null, null, .{
        .host_name = "ed25519.server.test",
        .now_sec = 1_796_300_000,
    });
}

// draft-ietf-tls-mldsa-06 §3.2 and RFC 9881 §2 — OpenSSL 3.6.5 runs a TLS 1.3
// ML-DSA-65 server; tls retains the 1,952-byte leaf key and verifies
// CertificateVerify through the provider seam.
test "OpenSSL s_server with ML-DSA-65 interoperates with tls client" {
    if (tls.capabilities.approved_only) return error.SkipZigTest;
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const cert_path = try path.join(arena, &.{ dir, "mldsa65-cert.pem" });
    const key_path = try path.join(arena, &.{ dir, "mldsa65-key.pem" });
    try writeCertPem(arena, cert_path, &fixtures.mldsa65_leaf_mldsa_der);
    try writeKeyPem(key_path, fixtures.mldsa65_leaf_key_pem);

    const port = try freePort();
    var server = try startServer(
        arena,
        cert_path,
        key_path,
        "TLS_AES_128_GCM_SHA256",
        port,
    );
    defer killChild(&server);
    const stream = try connectWithRetry(port);
    defer stream.close(testing.io);
    try clientInteropWithCertificatePolicy(stream, null, null, .{
        .host_name = "localhost",
        .now_sec = 1_800_000_000,
    });
}

// RFC 8446 §4.2.3, §4.4.3 and RFC 8032 — OpenSSL accepts the tls server's
// Ed25519 leaf and deterministic PureEdDSA CertificateVerify signature.
test "OpenSSL s_client interoperates with tls Ed25519 server" {
    if (tls.capabilities.approved_only) return error.SkipZigTest;
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    try runServerCredentialSuiteAgainst(arena, server_suites[0], &.{"openssl"}, .ed25519);
}

// draft-ietf-tls-mldsa-06 §3.2 and RFC 9881 §2 — OpenSSL accepts the tls
// server's ML-DSA-65 leaf and CertificateVerify signature. Completing the
// handshake is the evidence: the client verifies CertificateVerify against
// the leaf key to finish.
test "OpenSSL s_client interoperates with tls ML-DSA-65 server" {
    if (tls.capabilities.approved_only) return error.SkipZigTest;
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    try runServerCredentialSuiteAgainst(arena, server_suites[0], &.{"openssl"}, .mldsa65);
}

// RFC 8446 §4.6.1, §4.2.11 — OpenSSL stores a tls-issued ticket on the first
// connection and offers it on the second; the tls server selects the PSK.
test "OpenSSL s_client resumes with tls server-issued ticket" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const session_path = try path.join(arena, &.{ dir, "session.pem" });
    try runServerResumptionSuite(arena, session_path);
}

// RFC 8446 §4.2.8.2, §7.4 — OpenSSL independently validates the tls
// secp384r1 ServerHello share and derives matching handshake/traffic keys.
test "OpenSSL s_client interoperates with tls P-384 server" {
    if (!tls.capabilities.supportsGroup(.server, .secp384r1)) return error.SkipZigTest;

    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    try runServerGroup(arena, p384_group);
}

// RFC 10024 §4 — OpenSSL independently validates every tls server hybrid
// share layout and derives matching ECDHE + ML-KEM traffic keys.
test "OpenSSL s_client interoperates with tls RFC 10024 server groups" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tested = false;
    for (hybrid_groups) |group| {
        if (!tls.capabilities.supportsHybridGroup(.server, group.tls_group)) continue;
        tested = true;
        try runServerGroup(arena, group);
    }
    if (!tested) return error.SkipZigTest;
}

// draft-ietf-tls-mlkem §4.1-§4.2 — OpenSSL independently validates each
// standalone server ciphertext and derives matching traffic keys.
test "OpenSSL s_client interoperates with tls standalone ML-KEM server groups" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tested = false;
    for (standalone_kem_groups) |group| {
        if (!tls.capabilities.supportsKemGroup(.server, group.tls_group)) continue;
        if (!try opensslSupportsGroup(group)) continue;
        tested = true;
        try runServerGroup(arena, group);
    }
    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.1.4, §4.2.8 — OpenSSL's first share is P-256 while the server
// accepts only X25519MLKEM768, so the server must request a second ClientHello.
test "tls server forces OpenSSL s_client through hybrid HelloRetryRequest" {
    if (!tls.capabilities.supportsHybridGroup(.server, .x25519_mlkem768))
        return error.SkipZigTest;

    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();
    try runServerForcedHrr(arena);
}

// RFC 8446 §4.7.2, §4.4.2, §4.4.3 — tls server requiring client authentication
// accepts a client certificate presented by `openssl s_client -cert -key`.
test "OpenSSL s_client with -cert interoperates with tls server (required client auth)" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const client_cert_path = try path.join(arena, &.{ dir, "client.pem" });
    const client_key_path = try path.join(arena, &.{ dir, "client.key" });
    try genCert(client_cert_path, client_key_path);

    try runServerClientAuthSuite(arena, client_cert_path, client_key_path);
}

// draft-ietf-tls-mldsa-06 §3.2 — tls signs CertificateVerify with an
// ML-DSA-65 client key and OpenSSL's `s_server -Verify` accepts it under the
// ML-DSA client certificate as its own CAfile. This is the client signing
// path against a foreign verifier.
test "OpenSSL s_server -Verify accepts a tls ML-DSA-65 client certificate" {
    if (tls.capabilities.approved_only) return error.SkipZigTest;
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const server_cert_path = try path.join(arena, &.{ dir, "server.pem" });
    const server_key_path = try path.join(arena, &.{ dir, "server.key" });
    try genCert(server_cert_path, server_key_path);
    const client_ca_path = try path.join(arena, &.{ dir, "client_ca.pem" });
    try writeCertPem(arena, client_ca_path, &fixtures.mldsa65_client_der);

    try runClientAuthClientSuite(
        arena,
        server_cert_path,
        server_key_path,
        client_ca_path,
        .mldsa65,
    );
}

// draft-ietf-tls-mldsa-06 §3.2 — `openssl s_client` presents an ML-DSA-65
// client certificate and tls verifies its CertificateVerify. This is the
// client verification path against a foreign signer.
test "OpenSSL s_client presents an ML-DSA-65 client certificate to a tls server" {
    if (tls.capabilities.approved_only) return error.SkipZigTest;
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    const client_cert_path = try path.join(arena, &.{ dir, "client.pem" });
    const client_key_path = try path.join(arena, &.{ dir, "client.key" });
    try writeCertPem(arena, client_cert_path, &fixtures.mldsa65_client_der);
    try writeKeyPem(client_key_path, fixtures.mldsa65_leaf_key_pem);

    try runServerClientAuthSuite(arena, client_cert_path, client_key_path);
}

// #141 — a peer that reads its request and exits without ever dialing the
// server used to leave the server thread blocked in `accept` on its only
// socket. `join` then never returned, the test hung with no CPU use, and the
// error that explains it was never reached. The suite must return the client
// failure instead.
test "a peer that exits without connecting fails the server suite" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    // Reads the request off stdin, so the write side cannot race an early
    // exit, then fails. `sh` is the one interpreter every target has.
    const absent_peer = &.{ "sh", "-c", "cat >/dev/null; exit 1" };
    try testing.expectError(
        error.OpenSslClientFailed,
        runServerSuiteAgainst(arena, server_suites[0], absent_peer),
    );
}

// #141 — the suites used to bind fixed ports (16433+i, 16533, 21343, 21433+i),
// so a second checkout on the same host, or anything else holding the port,
// made the bind fail on one side and `accept` block on the other. Ports are
// kernel-assigned now, so two suites run at once on one host.
test "two server suites run at once on one host" {
    const Runner = struct {
        fn run(suite: ServerSuite, failure: *?anyerror) void {
            // A per-thread arena: the suite allocates and never frees.
            var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
            defer arena_allocator.deinit();
            runServerSuite(arena_allocator.allocator(), suite) catch |err| {
                failure.* = err;
            };
        }
    };

    var first_failure: ?anyerror = null;
    var second_failure: ?anyerror = null;
    const first: std.Thread = try .spawn(
        .{},
        Runner.run,
        .{ server_suites[0], &first_failure },
    );
    const second: std.Thread = try .spawn(
        .{},
        Runner.run,
        .{ server_suites[1], &second_failure },
    );
    first.join();
    second.join();

    try testing.expectEqual(@as(?anyerror, null), first_failure);
    try testing.expectEqual(@as(?anyerror, null), second_failure);
}

// RFC 8446 §4.7.2, §4.4.2, §4.4.3 — tls client presenting a certificate to
// `openssl s_server -Verify` completes the handshake and exchanges data.
test "tls client with credentials interoperates with OpenSSL s_server -Verify" {
    var arena_allocator: heap.ArenaAllocator = .init(testing.allocator);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(arena, &tmp);
    // s_server needs a server cert/key (self-signed) and a CAfile that trusts
    // the tls client's self-signed fixture certificate. The fixture cert is
    // self-signed, so its own PEM is the CAfile.
    const server_cert_path = try path.join(arena, &.{ dir, "server.pem" });
    const server_key_path = try path.join(arena, &.{ dir, "server.key" });
    try genCert(server_cert_path, server_key_path);
    const client_ca_path = try path.join(arena, &.{ dir, "client_ca.pem" });
    try writeFixtureCertPem(arena, client_ca_path);

    try runClientAuthClientSuite(
        arena,
        server_cert_path,
        server_key_path,
        client_ca_path,
        .ecdsa_p256,
    );
}

// RFC 8446 §4.6.3, §7.2 — tls-to-tls TCP loopback KeyUpdate round trip.
// The server initiates KeyUpdate(update_requested) over a real TCP connection;
// the client responds; both sides ratchet keys; application data flows under
// the new keys. Tested with ChaCha20-Poly1305 to reproduce the TLS-Anvil
// #71 scenario (BoringSSL + ChaCha20 + X25519 + CCS). Unlike the in-memory
// test, this exercises the real socket drive loop including record
// reassembly and partial reads.
test "tls-to-tls TCP KeyUpdate round trip with ChaCha20-Poly1305" {
    // An approved-only build does not advertise ChaCha20-Poly1305, so the
    // handshake cannot select this suite.
    if (!tls.capabilities.supportsCipherSuite(.chacha20_poly1305_sha256))
        return error.SkipZigTest;
    const KuCtx = struct {
        server_keypair: tls.x25519.KeyPair,
    };
    const server_keypair: tls.x25519.KeyPair = try .generate();
    var ctx: KuCtx = .{ .server_keypair = server_keypair };

    const ServerThread = struct {
        fn serveKeyUpdate(c: *KuCtx, listener: *Listener) !void {
            const stream = try listener.server.accept(testing.io);
            defer stream.close(testing.io);

            var random: tls.Random = .empty;
            entropy.fill(&random.data);
            const suites = [_]tls.CipherSuite{.chacha20_poly1305_sha256};
            var signer: tls.signature.PrivateKey = try .fromP256Scalar(server_scalar[0..32]);
            defer signer.deinit();
            var hs: tls.ServerHandshake = .init(
                .{
                    .supported_suites = &suites,
                    .credentials = .{ .single = try .init(
                        .init(&.{server_cert_der}),
                        signer.signer(),
                    ) },
                },
                .{
                    .keypairs = try .init(c.server_keypair),
                    .random = random,
                },
            );
            defer hs.deinit();

            var storage: tls.RecordBuffer.Storage = .empty;
            var rb: tls.RecordBuffer = .init(&storage.buffer);
            var out: tls.ServerHandshake.OutBuffer = .empty;
            var flight: tls.ServerHandshake.FlightBuffer = .empty;

            // Drive handshake.
            while (!hs.isConnected()) {
                const n = try tls.io.fill(testing.io, stream, &rb);
                if (n == 0) return error.ClientClosed;
                while (try rb.next()) |record| {
                    const ev = try hs.handleRecord(record, &out.buffer);
                    switch (ev) {
                        .write => |w| {
                            try tls.io.writeAll(testing.io, stream, w);
                            hs.completeWrite();
                            if (try hs.sendServerFlightBuffered(&flight)) |fb| {
                                try tls.io.writeAll(testing.io, stream, fb);
                                hs.completeWrite();
                            }
                        },
                        .none => {},
                        else => return error.UnexpectedDuringHandshake,
                    }
                }
            }

            // Server sends KeyUpdate(update_requested).
            const ku = try hs.sendKeyUpdate(&out.buffer, .update_requested);
            try tls.io.writeAll(testing.io, stream, ku);
            hs.completeWrite();

            // Echo loop: expect client's KeyUpdate response, then app data.
            while (true) {
                const n = try tls.io.fill(testing.io, stream, &rb);
                if (n == 0) return error.ClientClosed;
                while (try rb.next()) |record| {
                    const ev = try hs.handleRecord(record, &out.buffer);
                    switch (ev) {
                        .key_update => |ku_ev| {
                            if (ku_ev.response) |w| {
                                try tls.io.writeAll(testing.io, stream, w);
                                hs.completeWrite();
                            }
                        },
                        .application_data => |data| {
                            if (!mem.eql(u8, data, "after-ku")) return error.UnexpectedAppData;
                            const resp = try hs.sendApplicationData("pong-ku", &out.buffer);
                            try tls.io.writeAll(testing.io, stream, resp);
                            hs.completeWrite();
                            const close = try hs.sendAlert(.close_notify, &out.buffer);
                            try tls.io.writeAll(testing.io, stream, close);
                            hs.completeWrite();
                            return;
                        },
                        .write => |w| {
                            try tls.io.writeAll(testing.io, stream, w);
                            hs.completeWrite();
                        },
                        .closed => return,
                        .none => {},
                        // Tickets are server-issued (RFC 8446 §4.6.1).
                        .new_session_ticket => return error.UnexpectedServerEvent,
                    }
                }
            }
        }

        fn start(c: *KuCtx, listener: *Listener, failure: *?anyerror) void {
            serveKeyUpdate(c, listener) catch |err| {
                failure.* = err;
            };
        }
    };

    // The listener is bound before the thread starts, so its port is known
    // without a spin-wait, and an early client failure cancels `accept`
    // instead of leaving the join blocked (#141).
    var listener: Listener = try .init();
    defer listener.deinit();

    var server_failure: ?anyerror = null;
    const server_thread: std.Thread = try .spawn(
        .{},
        ServerThread.start,
        .{ &ctx, &listener, &server_failure },
    );
    // LIFO: the join runs before this check. `serveKeyUpdate` ends with
    // `error.ClientClosed` once the client hangs up; anything else is a bug.
    defer if (server_failure) |err| {
        assert(err == error.ClientClosed);
    };
    defer {
        listener.cancel();
        server_thread.join();
    }

    // Client side.
    const client_keypair: tls.x25519.KeyPair = try .generate();
    const addr: IpAddress = try .parse(host, listener.port);
    const stream = try addr.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);

    var random: tls.Random = .empty;
    entropy.fill(&random.data);
    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = random,
        .insecure_no_chain_anchor = true,
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();

    var out: tls.ClientHandshake.OutBuffer = .empty;
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    try tls.io.writeAll(testing.io, stream, try hs.start(&out.buffer));
    hs.completeWrite();

    while (!hs.isConnected()) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out.buffer)) {
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .application_data,
            .closed,
            .key_update,
            .new_session_ticket,
            => return error.UnexpectedDuringHandshake,
            .none => {},
        };
    }

    // Drive: expect server's KeyUpdate, then send app data under new keys.
    var saw_key_update = false;
    var got_pong = false;
    while (!got_pong) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) break;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out.buffer)) {
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
                // Send app data under the new keys after the KeyUpdate.
                if (!saw_key_update) {
                    saw_key_update = true;
                    const app = try hs.sendApplicationData("after-ku", &out.buffer);
                    try tls.io.writeAll(testing.io, stream, app);
                    hs.completeWrite();
                }
            },
            .application_data => |data| {
                if (!mem.eql(u8, data, "pong-ku")) return error.UnexpectedPong;
                got_pong = true;
            },
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .closed => return,
            .new_session_ticket => {},
            .none => {},
        };
    }
    try testing.expect(saw_key_update);
    try testing.expect(got_pong);
}

fn runClientSuite(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
    suite: []const u8,
) !void {
    const port = try freePort();
    var server = try startServer(arena, cert_path, key_path, suite, port);
    defer killChild(&server);
    const stream = try connectWithRetry(port);
    defer stream.close(testing.io);
    try clientInterop(stream, null, null);
}

/// OpenSSL 3.5 exposes `-tls-groups`; older versions reject the query, which
/// is also the signal to skip a group they cannot negotiate.
fn opensslSupportsGroup(group: InteropGroup) !bool {
    const argv = &.{ "openssl", "list", "-tls-groups" };
    var child = try std.process.spawn(testing.io, .{
        .argv = argv,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    errdefer killChild(&child);
    var output: [4096]u8 = undefined;
    const len = try readFileAll(child.stdout.?, &output);
    const term = try waitChild(&child);
    if (!exitedZero(term)) return false;
    var groups = mem.splitScalar(u8, mem.trim(u8, output[0..len], " \t\r\n"), ':');
    while (groups.next()) |name| {
        if (mem.eql(u8, name, group.openssl_name)) return true;
    }
    return false;
}

fn runClientGroup(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
    group: InteropGroup,
) !void {
    const port = try freePort();
    var server = try startServerWithGroup(arena, cert_path, key_path, group, port);
    defer killChild(&server);
    const stream = try connectWithRetry(port);
    defer stream.close(testing.io);
    try clientInterop(stream, group.tls_group, group.tls_group);
}

fn runClientForcedHrr(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
) !void {
    const port = try freePort();
    var server = try startServerForcedHrr(arena, cert_path, key_path, port);
    defer killChild(&server);
    const stream = try connectWithRetry(port);
    defer stream.close(testing.io);
    try clientInterop(stream, .x25519_mlkem768, null);

    // The configuration proves that a retry was necessary; OpenSSL's message
    // trace independently proves that the peer actually emitted one. A single
    // short read is enough because HRR precedes every later handshake message.
    var trace: [16384]u8 = undefined;
    var reader_buf: [1024]u8 = undefined;
    var reader = server.stdout.?.readerStreaming(testing.io, &reader_buf);
    var trace_slices: [1][]u8 = .{&trace};
    const trace_len = try reader.interface.readVec(&trace_slices);
    // OpenSSL -msg labels HRR as ServerHello, so match the RFC 8446 §4.1.3
    // sentinel rather than depending on a presentation-only message label.
    if (!mem.containsAtLeast(u8, trace[0..trace_len], 1, "cf 21 ad 74 e5 9a 61 11"))
        return error.OpenSslServerDidNotSendHrr;
}

fn runResumptionInterop(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
) !void {
    const port = try freePort();
    var server = try startServer(arena, cert_path, key_path, "TLS_AES_128_GCM_SHA256", port);
    defer killChild(&server);

    // Connection 1: full handshake, capture the NewSessionTicket.
    const stream1 = try connectWithRetry(port);
    var ticket: tls.ClientHandshake.SessionTicket = try clientInteropCaptureTicket(stream1);
    defer ticket.secureZero();
    stream1.close(testing.io);

    // Connection 2: offer the ticket and resume.
    const stream2 = try connectWithRetry(port);
    defer stream2.close(testing.io);
    try clientInteropResume(stream2, &ticket);
}

fn runEarlyDataInterop(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
) !void {
    const port = try freePort();
    // Start s_server with -early_data to accept 0-RTT.
    const port_str = try arena.print("{d}", .{port});
    const argv = &.{
        "openssl",                "s_server",
        "-tls1_3",                "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-key",
        key_path,                 "-cert",
        cert_path,                "-port",
        port_str,                 "-www",
        "-alpn",                  alpn_protocol,
        "-early_data",            "-max_early_data",
        "16384",                  "-no_anti_replay",
    };
    var server = try std.process.spawn(testing.io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer killChild(&server);

    // Connection 1: full handshake, capture the NST (with early_data).
    const stream1 = try connectWithRetry(port);
    var ticket: tls.ClientHandshake.SessionTicket = try clientInteropCaptureTicket(stream1);
    defer ticket.secureZero();
    stream1.close(testing.io);

    if (ticket.max_early_data_size == null) return error.NoEarlyDataInTicket;

    // Connection 2: offer early_data + send 0-RTT data, then resume.
    const stream2 = try connectWithRetry(port);
    defer stream2.close(testing.io);
    try clientEarlyDataInterop(stream2, &ticket);
}

fn genCert(cert_path: []const u8, key_path: []const u8) !void {
    const argv = &.{
        "openssl",                 "req",     "-x509",
        "-newkey",                 "ec",      "-pkeyopt",
        "ec_paramgen_curve:P-256", "-keyout", key_path,
        "-out",                    cert_path, "-days",
        "1",                       "-nodes",  "-subj",
        "/CN=localhost",           "-addext", "subjectAltName=DNS:localhost",
    };
    var child = try std.process.spawn(testing.io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try waitChild(&child);
    if (!exitedZero(term)) return error.CertGenFailed;
}

fn startServer(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
    suite: []const u8,
    port: u16,
) !Child {
    const port_str = try arena.print("{d}", .{port});
    const argv = &.{
        "openssl", "s_server",
        "-tls1_3", "-ciphersuites",
        suite,     "-key",
        key_path,  "-cert",
        cert_path, "-port",
        port_str,  "-www",
        "-alpn",   alpn_protocol,
        "-quiet",
    };
    return std.process.spawn(testing.io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

fn startServerForcedHrr(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
    port: u16,
) !Child {
    const port_str = try arena.print("{d}", .{port});
    const argv = &.{
        "openssl",                "s_server",
        "-tls1_3",                "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-groups",
        "X25519MLKEM768",         "-key",
        key_path,                 "-cert",
        cert_path,                "-port",
        port_str,                 "-www",
        "-alpn",                  alpn_protocol,
        "-msg",                   "-quiet",
    };
    return std.process.spawn(testing.io, .{
        .argv = argv,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

fn startServerWithGroup(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
    group: InteropGroup,
    port: u16,
) !Child {
    const port_str = try arena.print("{d}", .{port});
    const argv = &.{
        "openssl",                "s_server",
        "-tls1_3",                "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-groups",
        group.openssl_name,       "-key",
        key_path,                 "-cert",
        cert_path,                "-port",
        port_str,                 "-www",
        "-alpn",                  alpn_protocol,
        "-quiet",
    };
    return std.process.spawn(testing.io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

fn clientInterop(
    stream: Stream,
    group: ?tls.kex.NamedGroup,
    initial_share: ?tls.kex.NamedGroup,
) !void {
    return clientInteropWithCertificatePolicy(stream, group, initial_share, .{});
}

const CertificatePolicy = struct {
    host_name: []const u8 = "localhost",
    now_sec: i64 = 0,
    record_size_limit: ?u16 = null,
};

fn clientInteropWithCertificatePolicy(
    stream: Stream,
    group: ?tls.kex.NamedGroup,
    initial_share: ?tls.kex.NamedGroup,
    policy: CertificatePolicy,
) !void {
    return clientInteropConfigured(stream, group, initial_share, policy, .configured);
}

/// Whether the peer under test gets an explicit key-exchange policy or the
/// one this build ships. A named argument so the call site says which.
const PolicySource = enum { configured, shipped_default };

/// `shipped_default` leaves `ClientHandshake.Config` untouched, so the client
/// advertises and shares whatever this build ships by default. That is the
/// wire shape a real caller gets, and OpenSSL must answer it.
fn clientInteropConfigured(
    stream: Stream,
    group: ?tls.kex.NamedGroup,
    initial_share: ?tls.kex.NamedGroup,
    policy: CertificatePolicy,
    source: PolicySource,
) !void {
    const kp: tls.x25519.KeyPair = try .generate();
    var random: tls.Random = .empty;
    entropy.fill(&random.data);

    var keypairs: tls.ClientHandshake.KeyPairs = try .init(kp);
    if (group == .secp384r1 or group == .secp384r1_mlkem1024)
        keypairs.useP384(try .generate());
    const hybrid_group = if (group) |selected|
        if (selected.hybridSpec() != null) selected else null
    else
        null;
    const kem_group = if (group) |selected|
        if (selected.kemParameterSet() != null) selected else null
    else
        null;
    const groups = [_]tls.kex.NamedGroup{hybrid_group orelse .x25519_mlkem768};
    const kem_groups = [_]tls.kex.NamedGroup{kem_group orelse .mlkem768};
    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs_config: tls.ClientHandshake.Config = .{
        .keypairs = keypairs,
        .host_name = policy.host_name,
        .now_sec = policy.now_sec,
        .random = random,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = &.{alpn_protocol},
        .record_size_limit = policy.record_size_limit,
        .leaf_key_storage = &leaf_key_storage,
    };
    if (source == .configured) {
        hs_config.hybrid = if (hybrid_group != null) .{
            .supported_groups = &groups,
            .initial_key_share = initial_share,
        } else .empty;
        hs_config.kem_groups = if (kem_group != null) &kem_groups else &.{};
    }
    var hs: tls.ClientHandshake = .init(hs_config);
    defer hs.deinit();

    var out: [4096]u8 = undefined;
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    try tls.io.writeAll(testing.io, stream, try hs.start(&out));
    hs.completeWrite();

    try clientDriveHandshake(&hs, stream, &rb, &out, policy.record_size_limit);
    try testing.expectEqualStrings(alpn_protocol, hs.selectedAlpnProtocol().?);
    if (source == .shipped_default) {
        // The shipped default must actually be negotiated, not merely offered.
        try testing.expectEqual(.x25519_mlkem768, hs.negotiatedGroup().?);
    } else if (group) |selected| {
        try testing.expectEqual(selected, hs.negotiatedGroup().?);
    }

    const request = try hs.sendApplicationData("GET / HTTP/1.0\r\n\r\n", &out);
    try tls.io.writeAll(testing.io, stream, request);
    hs.completeWrite();
    try clientAwaitResponse(&hs, stream, &rb, &out);
}

fn clientDriveHandshake(
    hs: *tls.ClientHandshake,
    stream: Stream,
    rb: *tls.RecordBuffer,
    out: []u8,
    record_limit: ?u16,
) !void {
    var protected_records: u32 = 0;
    var max_protected_inner: usize = 0;
    while (!hs.isConnected()) {
        const n = try tls.io.fill(testing.io, stream, rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| {
            if (record_limit != null) {
                const header = try tls.frame.parseHeader(record);
                if (header.content_type == .application_data) {
                    try testing.expect(header.length() > tls.aead.tag_len);
                    max_protected_inner = @max(
                        max_protected_inner,
                        @as(usize, header.length() - tls.aead.tag_len),
                    );
                    protected_records += 1;
                }
            }
            switch (try hs.handleRecord(record, out)) {
                .write => |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                },
                .key_update => |update| {
                    if (update.response) |w| {
                        try tls.io.writeAll(testing.io, stream, w);
                        hs.completeWrite();
                    }
                },
                .application_data,
                .closed,
                .new_session_ticket,
                => return error.UnexpectedDuringHandshake,
                .none => {},
            }
        }
    }
    if (record_limit) |offered| {
        // Assert the negotiated state, not just the offer. A peer that answers
        // record_size_limit sets the client's RX limit to the offer; a peer
        // that ignores it (OpenSSL 3.5.x) leaves both directions at the
        // default TLSInnerPlaintext limit. Only the first case permits a
        // record-size assertion.
        const negotiated_inner = hs.maxInboundPlaintext() + 1;
        if (negotiated_inner < tls.frame.max_plaintext_len + 1) {
            try testing.expectEqual(@as(usize, offered), negotiated_inner);
            try testing.expect(max_protected_inner <= negotiated_inner);
        } else {
            try testing.expectEqual(tls.frame.max_plaintext_len, hs.maxInboundPlaintext());
            try testing.expectEqual(tls.frame.max_plaintext_len, hs.maxOutboundPlaintext());
        }
        try testing.expect(protected_records > 1);
    }
}

fn clientAwaitResponse(
    hs: *tls.ClientHandshake,
    stream: Stream,
    rb: *tls.RecordBuffer,
    out: []u8,
) !void {
    while (true) {
        const n = try tls.io.fill(testing.io, stream, rb);
        if (n == 0) break;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, out)) {
            .application_data => |data| if (mem.startsWith(u8, data, "HTTP/1.0 200")) return,
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |update| {
                if (update.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .new_session_ticket => {},
            .none => {},
            .closed => return error.ServerClosedBeforeResponse,
        };
    }
    return error.NoHttpResponse;
}

/// Connection 1 of PSK resumption: complete a full handshake, capture the
/// NewSessionTicket the server issues post-handshake, derive a SessionTicket,
/// and exchange a request/response so the connection closes cleanly.
fn clientInteropCaptureTicket(stream: Stream) !tls.ClientHandshake.SessionTicket {
    const kp: tls.x25519.KeyPair = try .generate();
    var random: tls.Random = .empty;
    entropy.fill(&random.data);

    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        .keypairs = try .init(kp),
        .host_name = "localhost",
        .now_sec = 0,
        .random = random,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = &.{alpn_protocol},
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();

    var out: [4096]u8 = undefined;
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    try tls.io.writeAll(testing.io, stream, try hs.start(&out));
    hs.completeWrite();

    while (!hs.isConnected()) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out)) {
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .application_data,
            .closed,
            .new_session_ticket,
            => return error.UnexpectedDuringHandshake,
            .none => {},
        };
    }

    // Read post-handshake records until a NewSessionTicket arrives. The server
    // may send the NST immediately or after the request; send the GET and read
    // until both the NST and the response are seen.
    const request = try hs.sendApplicationData("GET / HTTP/1.0\r\n\r\n", &out);
    try tls.io.writeAll(testing.io, stream, request);
    hs.completeWrite();

    var ticket: ?tls.ClientHandshake.SessionTicket = null;
    var got_response = false;
    while (true) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) break;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out)) {
            .new_session_ticket => |nst| {
                ticket = try hs.deriveSessionTicket(nst);
            },
            .application_data => |data| if (mem.startsWith(u8, data, "HTTP/1.0 200")) {
                got_response = true;
            },
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .closed => break,
            .none => {},
        };
        if (ticket != null and got_response) break;
    }
    if (ticket == null) return error.NoSessionTicket;
    return ticket.?;
}

/// Connection 2 of PSK resumption: offer the captured ticket and complete the
/// resumed handshake, then exchange application data.
fn clientInteropResume(stream: Stream, ticket: *const tls.ClientHandshake.SessionTicket) !void {
    const kp: tls.x25519.KeyPair = try .generate();
    var random: tls.Random = .empty;
    entropy.fill(&random.data);

    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        .keypairs = try .init(kp),
        .host_name = "localhost",
        .now_sec = 0,
        .random = random,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = &.{alpn_protocol},
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();

    var out: [4096]u8 = undefined;
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    try tls.io.writeAll(testing.io, stream, try hs.startWithPsk(&out, .{ .resumption = .{
        .ticket = ticket,
        .age_ms = 0,
    } }));
    hs.completeWrite();

    while (!hs.isConnected()) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out)) {
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .application_data,
            .closed,
            .new_session_ticket,
            => return error.UnexpectedDuringHandshake,
            .none => {},
        };
    }

    const request = try hs.sendApplicationData("GET / HTTP/1.0\r\n\r\n", &out);
    try tls.io.writeAll(testing.io, stream, request);
    hs.completeWrite();

    while (true) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) break;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out)) {
            .application_data => |data| if (mem.startsWith(u8, data, "HTTP/1.0 200")) return,
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .new_session_ticket => {},
            .none => {},
            .closed => return error.ServerClosedBeforeResponse,
        };
    }
    return error.NoHttpResponse;
}

/// Connection 2 of 0-RTT: offer early_data + send 0-RTT data, then complete
/// the resumed handshake and exchange application data.
fn clientEarlyDataInterop(
    stream: Stream,
    ticket: *const tls.ClientHandshake.SessionTicket,
) !void {
    const kp: tls.x25519.KeyPair = try .generate();
    var random: tls.Random = .empty;
    entropy.fill(&random.data);

    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        .keypairs = try .init(kp),
        .host_name = "localhost",
        .now_sec = 0,
        .random = random,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = &.{alpn_protocol},
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();

    var out: [4096]u8 = undefined;
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    // Send the PSK ClientHello with early_data.
    try tls.io.writeAll(testing.io, stream, try hs.startWithPsk(&out, .{ .resumption = .{
        .ticket = ticket,
        .age_ms = 0,
        .early_data = .offer,
    } }));
    hs.completeWrite();

    // Send 0-RTT data immediately (before the server responds).
    const early = try hs.sendEarlyData("GET / HTTP/1.0\r\n\r\n", &out);
    try tls.io.writeAll(testing.io, stream, early);
    hs.completeWrite();

    // Process the server's response (ServerHello + flight).
    while (!hs.isConnected()) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out)) {
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .application_data,
            .closed,
            .new_session_ticket,
            => return error.UnexpectedDuringHandshake,
            .none => {},
        };
    }

    // Read the server's response (the 0-RTT data was the GET request).
    while (true) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) break;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out)) {
            .application_data => |data| if (mem.startsWith(u8, data, "HTTP/1.0 200")) return,
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .new_session_ticket => {},
            .none => {},
            .closed => return error.ServerClosedBeforeResponse,
        };
    }
    return error.NoHttpResponse;
}

const ServerCredential = enum { ecdsa_p256, ed25519, mldsa65 };

const ServerArgs = struct {
    suite: tls.CipherSuite,
    group: ?tls.kex.NamedGroup = null,
    credential: ServerCredential = .ecdsa_p256,
    /// Pinned classical group list, or the one this build ships.
    source: PolicySource = .configured,
    /// The group the handshake settled on, recorded by the server thread.
    negotiated_group: ?tls.kex.NamedGroup = null,
    /// The server thread records its outcome here so a failure surfaces as
    /// itself rather than as a generic missing response. `error.ClientClosed`
    /// is how `serve` ends when the peer hangs up, so callers ignore it.
    failure: ?anyerror = null,
    /// Captured RFC 9266 output for the exporter interop case.
    exporter: ?*[32]u8 = null,
};

const server_ticket_identity = "tls-openssl-resumption";

const ServerTicketState = struct {
    psk: [48]u8 = @splat(0),
    psk_len: u8 = 0,
    cipher_suite: tls.CipherSuite = .aes_128_gcm_sha256,
    did_resume: bool = false,

    fn lookup(
        context: *anyopaque,
        query: *const tls.ServerHandshake.PskQuery,
        out: *tls.ServerHandshake.PskEntry,
    ) bool {
        const self: *ServerTicketState = @ptrCast(@alignCast(context));
        if (!mem.eql(u8, query.identity, server_ticket_identity)) return false;
        out.* = .init(self.psk[0..self.psk_len], self.cipher_suite);
        return true;
    }
};

const ServerTicketPhase = enum {
    none,
    issue,
    reuse,
};

const ServerResumptionArgs = struct {
    ticket: ServerTicketState = .{},
    failure: ?anyerror = null,
};

fn runServerSuite(arena: Allocator, suite: ServerSuite) !void {
    return runServerSuiteAgainst(arena, suite, &.{"openssl"});
}

fn runServerExporterSuite(arena: Allocator, suite: ServerSuite) !void {
    var listener: Listener = try .init();
    defer listener.deinit();

    var expected: [32]u8 = undefined;
    var args: ServerArgs = .{ .suite = suite.tls_suite, .exporter = &expected };
    const thread: std.Thread = try .spawn(.{}, serverThread, .{ &listener, &args });
    const peer = driveExporterPeer(arena, suite.openssl_name, listener.port);
    listener.cancel();
    thread.join();
    const outcome = try peer;

    if (!outcome.exited_ok) return error.OpenSslClientFailed;
    if (args.failure) |err| if (err != error.ClientClosed) return err;
    if (!outcome.saw_response) return error.NoServerResponse;
    const actual = outcome.keying_material orelse return error.MissingKeyingMaterial;
    try testing.expectEqualSlices(u8, &expected, &actual);
}

/// `program` is the peer executable. The suite runs `openssl s_client`; the
/// cancellation test runs a program that exits without dialing the server,
/// which must fail the test instead of hanging it (#141).
fn runServerSuiteAgainst(arena: Allocator, suite: ServerSuite, program: []const []const u8) !void {
    return runServerCredentialSuiteAgainst(arena, suite, program, .ecdsa_p256);
}

fn runServerCredentialSuiteAgainst(
    arena: Allocator,
    suite: ServerSuite,
    program: []const []const u8,
    credential: ServerCredential,
) !void {
    var listener: Listener = try .init();
    defer listener.deinit();

    var args: ServerArgs = .{ .suite = suite.tls_suite, .credential = credential };
    const thread: std.Thread = try .spawn(.{}, serverThread, .{ &listener, &args });

    const peer = driveSinglePeer(arena, program, suite.openssl_name, listener.port);
    listener.cancel();
    thread.join();
    const outcome = try peer;

    if (!outcome.exited_ok) return error.OpenSslClientFailed;
    if (args.failure) |err| if (err != error.ClientClosed) return err;
    if (!outcome.saw_response) return error.NoServerResponse;
}

fn runServerResumptionSuite(arena: Allocator, session_path: []const u8) !void {
    var listener: Listener = try .init();
    defer listener.deinit();

    var args: ServerResumptionArgs = .{};
    defer std.crypto.secureZero(u8, &args.ticket.psk);
    const thread: std.Thread = try .spawn(.{}, resumptionServerThread, .{ &listener, &args });

    const peers = driveResumptionPeers(arena, session_path, listener.port);
    listener.cancel();
    thread.join();
    const outcome = try peers;

    if (!outcome.first.exited_ok) return error.OpenSslClientFailed;
    if (!outcome.first.saw_response) return error.NoServerResponse;
    if (!outcome.second.exited_ok) return error.OpenSslClientFailed;
    if (args.failure) |err| if (err != error.ClientClosed) return err;
    if (!outcome.second.saw_response) return error.NoServerResponse;
    if (!args.ticket.did_resume) return error.OpenSslClientDidNotResume;
}

fn runServerGroup(arena: Allocator, group: InteropGroup) !void {
    var listener: Listener = try .init();
    defer listener.deinit();

    var args: ServerArgs = .{
        .suite = .aes_128_gcm_sha256,
        .group = group.tls_group,
    };
    const thread: std.Thread = try .spawn(.{}, serverThread, .{ &listener, &args });

    const peer = driveGroupPeer(arena, group, listener.port);
    listener.cancel();
    thread.join();
    const outcome = try peer;

    if (!outcome.exited_ok) return error.OpenSslClientFailed;
    if (args.failure) |err| if (err != error.ClientClosed) return err;
    if (!outcome.saw_response) return error.NoServerResponse;
    try testing.expectEqual(group.tls_group, args.negotiated_group.?);
}

fn runServerForcedHrr(arena: Allocator) !void {
    var listener: Listener = try .init();
    defer listener.deinit();
    var args: ServerArgs = .{
        .suite = .aes_128_gcm_sha256,
        .group = .x25519_mlkem768,
    };
    const thread: std.Thread = try .spawn(.{}, serverThread, .{ &listener, &args });

    const peer = driveForcedHrrPeer(arena, listener.port);
    listener.cancel();
    thread.join();
    const outcome = try peer;
    if (!outcome.exited_ok) return error.OpenSslClientFailed;
    if (args.failure) |err| if (err != error.ClientClosed) return err;
    if (!outcome.saw_response) return error.NoServerResponse;
    if (!outcome.saw_hrr) return error.TlsServerDidNotSendHrr;
}

/// What one peer left behind. Which half is a failure belongs to the caller,
/// because the peer that exits at once is the expected result in the
/// cancellation test.
const PeerOutcome = struct {
    exited_ok: bool,
    saw_response: bool,
    saw_hrr: bool,
    keying_material: ?[32]u8 = null,
};

/// Feeds the peer one request and records what it said. The caller cancels
/// the listener, so this returns the error rather than deciding its meaning.
fn drivePeer(child: *Child) !PeerOutcome {
    defer killChild(child);
    try writeFileAll(child.stdin.?, "GET / HTTP/1.0\r\n\r\n");
    closeFile(child.stdin.?);
    child.stdin = null;

    var stdout_buf: [65536]u8 = undefined;
    const n = try readFileAll(child.stdout.?, &stdout_buf);
    const term = try waitChild(child);
    var keying_material: ?[32]u8 = null;
    const marker = "Keying material: ";
    if (mem.find(u8, stdout_buf[0..n], marker)) |position| {
        const start = position + marker.len;
        if (start + 64 <= n) {
            var decoded: [32]u8 = undefined;
            _ = try std.fmt.hexToBytes(&decoded, stdout_buf[start..][0..64]);
            keying_material = decoded;
        }
    }
    return .{
        .exited_ok = exitedZero(term),
        .saw_response = mem.containsAtLeast(u8, stdout_buf[0..n], 1, "hello"),
        .saw_hrr = mem.containsAtLeast(
            u8,
            stdout_buf[0..n],
            1,
            "cf 21 ad 74 e5 9a 61 11",
        ),
        .keying_material = keying_material,
    };
}

fn driveSinglePeer(
    arena: Allocator,
    program: []const []const u8,
    suite: []const u8,
    port: u16,
) !PeerOutcome {
    var child = try startClient(arena, program, suite, port);
    return drivePeer(&child);
}

fn driveExporterPeer(arena: Allocator, suite: []const u8, port: u16) !PeerOutcome {
    var child = try startClientExporter(arena, suite, port);
    return drivePeer(&child);
}

fn driveGroupPeer(arena: Allocator, group: InteropGroup, port: u16) !PeerOutcome {
    var child = try startClientWithGroup(arena, group, port);
    return drivePeer(&child);
}

fn driveForcedHrrPeer(arena: Allocator, port: u16) !PeerOutcome {
    var child = try startClientForcedHrr(arena, port);
    return drivePeer(&child);
}

const ResumptionPeers = struct {
    first: PeerOutcome,
    second: PeerOutcome,
};

fn driveResumptionPeers(
    arena: Allocator,
    session_path: []const u8,
    port: u16,
) !ResumptionPeers {
    const first = blk: {
        var child = try startClientSaveSession(arena, session_path, port);
        break :blk try drivePeer(&child);
    };
    const second = blk: {
        var child = try startClientReuseSession(arena, session_path, port);
        break :blk try drivePeer(&child);
    };
    return .{ .first = first, .second = second };
}

fn startClient(
    arena: Allocator,
    program: []const []const u8,
    suite: []const u8,
    port: u16,
) !Child {
    const port_str = try arena.print("{d}", .{port});
    const connect_to = try arena.print("{s}:{s}", .{ host, port_str });
    const tail = [_][]const u8{
        "s_client",      "-tls1_3",
        "-connect",      connect_to,
        "-ciphersuites", suite,
        "-alpn",         alpn_protocol,
        "-quiet",
    };
    const argv = try arena.alloc([]const u8, program.len + tail.len);
    @memcpy(argv[0..program.len], program);
    @memcpy(argv[program.len..], &tail);
    return std.process.spawn(testing.io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

fn startClientExporter(arena: Allocator, suite: []const u8, port: u16) !Child {
    const port_str = try arena.print("{d}", .{port});
    const connect_to = try arena.print("{s}:{s}", .{ host, port_str });
    const argv = &.{
        "openssl",          "s_client",
        "-tls1_3",          "-connect",
        connect_to,         "-ciphersuites",
        suite,              "-alpn",
        alpn_protocol,      "-ign_eof",
        "-keymatexport",    "EXPORTER-Channel-Binding",
        "-keymatexportlen", "32",
    };
    return spawnClient(argv);
}

fn startClientSaveSession(
    arena: Allocator,
    session_path: []const u8,
    port: u16,
) !Child {
    const port_str = try arena.print("{d}", .{port});
    const connect_to = try arena.print("{s}:{s}", .{ host, port_str });
    const argv = &.{
        "openssl",                "s_client",
        "-tls1_3",                "-connect",
        connect_to,               "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-alpn",
        alpn_protocol,            "-sess_out",
        session_path,             "-quiet",
    };
    return spawnClient(argv);
}

fn startClientReuseSession(
    arena: Allocator,
    session_path: []const u8,
    port: u16,
) !Child {
    const port_str = try arena.print("{d}", .{port});
    const connect_to = try arena.print("{s}:{s}", .{ host, port_str });
    const argv = &.{
        "openssl",                "s_client",
        "-tls1_3",                "-connect",
        connect_to,               "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-alpn",
        alpn_protocol,            "-sess_in",
        session_path,             "-quiet",
    };
    return spawnClient(argv);
}

fn spawnClient(argv: []const []const u8) !Child {
    return std.process.spawn(testing.io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

fn startClientWithGroup(arena: Allocator, group: InteropGroup, port: u16) !Child {
    const port_str = try arena.print("{d}", .{port});
    const connect_to = try arena.print("{s}:{s}", .{ host, port_str });
    const argv = &.{
        "openssl",                "s_client",
        "-tls1_3",                "-connect",
        connect_to,               "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-groups",
        group.openssl_name,       "-alpn",
        alpn_protocol,            "-quiet",
    };
    return std.process.spawn(testing.io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

fn startClientForcedHrr(arena: Allocator, port: u16) !Child {
    const port_str = try arena.print("{d}", .{port});
    const connect_to = try arena.print("{s}:{s}", .{ host, port_str });
    const argv = &.{
        "openssl",                "s_client",
        "-tls1_3",                "-connect",
        connect_to,               "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-groups",
        "P-256:X25519MLKEM768",   "-alpn",
        alpn_protocol,            "-msg",
        "-quiet",
    };
    return spawnClient(argv);
}

/// Runs on the server thread and records its outcome in `args`, so a failure
/// in `serve` surfaces as itself instead of as a missing response. Returning
/// `void` keeps the thread entry unwrapped: the caller reads the reason after
/// `join`.
fn serverThread(listener: *Listener, args: *ServerArgs) void {
    serveSuite(listener, args) catch |err| {
        args.failure = err;
    };
}

fn serveSuite(listener: *Listener, args: *ServerArgs) !void {
    const stream = try listener.server.accept(testing.io);
    defer stream.close(testing.io);
    try serve(stream, args.suite, args.group, args.credential, null, .none, args);
}

fn resumptionServerThread(listener: *Listener, args: *ServerResumptionArgs) void {
    serveResumption(listener, args) catch |err| {
        args.failure = err;
    };
}

fn serveResumption(listener: *Listener, args: *ServerResumptionArgs) !void {
    {
        const stream = try listener.server.accept(testing.io);
        defer stream.close(testing.io);
        try serve(stream, .aes_128_gcm_sha256, null, .ecdsa_p256, &args.ticket, .issue, null);
    }
    {
        const stream = try listener.server.accept(testing.io);
        defer stream.close(testing.io);
        try serve(stream, .aes_128_gcm_sha256, null, .ecdsa_p256, &args.ticket, .reuse, null);
    }
}

fn serve(
    stream: Stream,
    suite: tls.CipherSuite,
    group: ?tls.kex.NamedGroup,
    credential: ServerCredential,
    ticket_state: ?*ServerTicketState,
    ticket_phase: ServerTicketPhase,
    record: ?*ServerArgs,
) !void {
    const server_keypair: tls.x25519.KeyPair = try .generate();
    var server_random: tls.Random = .empty;
    entropy.fill(&server_random.data);

    var keypairs: tls.ServerHandshake.KeyPairs = try .init(server_keypair);
    if (group == .secp384r1 or group == .secp384r1_mlkem1024)
        keypairs.useP384(try .generate());
    const hybrid_group = if (group) |selected|
        if (selected.hybridSpec() != null) selected else null
    else
        null;
    const kem_group = if (group) |selected|
        if (selected.kemParameterSet() != null) selected else null
    else
        null;
    const groups = [_]tls.kex.NamedGroup{hybrid_group orelse .x25519_mlkem768};
    const kem_groups = [_]tls.kex.NamedGroup{kem_group orelse .mlkem768};
    const supported = [_]tls.CipherSuite{suite};
    var signer = switch (credential) {
        .ecdsa_p256 => try tls.signature.PrivateKey.fromP256Scalar(server_scalar[0..32]),
        .ed25519 => try tls.signature.PrivateKey.fromPemAuto(fixtures.ed25519_key_pem),
        .mldsa65 => try tls.signature.PrivateKey.fromPem(.mldsa65, fixtures.mldsa65_leaf_key_pem),
    };
    defer signer.deinit();
    const certificate_der = switch (credential) {
        .ecdsa_p256 => server_cert_der,
        .ed25519 => &fixtures.ed25519_cert_der,
        .mldsa65 => &fixtures.mldsa65_leaf_mldsa_der,
    };
    var server_config: tls.ServerHandshake.ServerConfig = .{
        .supported_suites = &supported,
        .alpn_protocols = &.{alpn_protocol},
        .credentials = .{ .single = try .init(.init(&.{certificate_der}), signer.signer()) },
    };
    server_config.psk_lookup = if (ticket_phase == .reuse) .{
        .context = ticket_state.?,
        .lookup = ServerTicketState.lookup,
    } else null;
    const shipped_default = record != null and record.?.source == .shipped_default;
    if (!shipped_default) {
        server_config.kem_groups = if (kem_group != null) &kem_groups else &.{};
        server_config.hybrid_groups = if (hybrid_group != null) &groups else &.{};
    }
    const hs_config: tls.ServerHandshake.Config = .{
        .keypairs = keypairs,
        .random = server_random,
    };
    var hs: tls.ServerHandshake = .init(server_config, hs_config);
    defer hs.deinit();

    // Function-scope defer: an `if` block would run it at the end of the block,
    // before the handshake exists.
    defer {
        if (record) |capture| capture.negotiated_group = hs.negotiatedGroup();
    }
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);
    var out: [32768]u8 = undefined;
    serveRecords(&hs, stream, ticket_state, ticket_phase, &rb, &out) catch |err| {
        sendBestEffortAlert(&hs, stream, err, &out);
        return err;
    };
    if (record) |capture| if (capture.exporter) |exported|
        try hs.exportKeyingMaterial("EXPORTER-Channel-Binding", null, exported);
}

/// The handshake and application loop of `serve`. Zig 0.17 removed the
/// capturing `errdefer`, so the caller sends the alert for the error this
/// returns while the engine is still alive.
fn serveRecords(
    hs: *tls.ServerHandshake,
    stream: Stream,
    ticket_state: ?*ServerTicketState,
    ticket_phase: ServerTicketPhase,
    rb: *tls.RecordBuffer,
    out: *[32768]u8,
) !void {
    while (!hs.isConnected()) {
        const n = try tls.io.fill(testing.io, stream, rb);
        if (n == 0) return error.ClientClosed;
        while (try rb.next()) |record| {
            const ev = try hs.handleRecord(record, out);
            switch (ev) {
                .write => |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                    if (try hs.sendServerFlight(out)) |flight| {
                        try tls.io.writeAll(testing.io, stream, flight);
                        hs.completeWrite();
                    }
                },
                .key_update => |ku| {
                    if (ku.response) |w| {
                        try tls.io.writeAll(testing.io, stream, w);
                        hs.completeWrite();
                    }
                },
                .none => {},
                .application_data => return error.UnexpectedDuringHandshake,
                .closed => return error.UnexpectedDuringHandshake,
                // Tickets are server-issued (RFC 8446 §4.6.1).
                .new_session_ticket => return error.UnexpectedDuringHandshake,
            }
            if (hs.isConnected()) break;
        }
    }

    if (ticket_state) |state| switch (ticket_phase) {
        .none => {},
        .issue => {
            var ticket_psk = try hs.deriveTicketPsk();
            defer ticket_psk.secureZero();
            @memcpy(state.psk[0..ticket_psk.psk.len], ticket_psk.psk.constSlice());
            state.psk_len = ticket_psk.psk.len;
            state.cipher_suite = ticket_psk.cipher_suite;
            var age_add_bytes: [4]u8 = undefined;
            entropy.fill(&age_add_bytes);
            const ticket_record = try hs.sendNewSessionTicket(
                &ticket_psk,
                .{
                    .ticket_lifetime = 3600,
                    .ticket_age_add = mem.readInt(u32, &age_add_bytes, .big),
                    .ticket = server_ticket_identity,
                },
                out,
            );
            try tls.io.writeAll(testing.io, stream, ticket_record);
            hs.completeWrite();
        },
        .reuse => state.did_resume = hs.isResumed(),
    };
    while (true) {
        while (try rb.next()) |record| switch (try hs.handleRecord(record, out)) {
            .application_data => |data| return sendResponse(stream, hs, data, out),
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .closed => return,
            .none => {},
            // Tickets are server-issued (RFC 8446 §4.6.1).
            .new_session_ticket => return error.UnexpectedServerEvent,
        };
        const n = try tls.io.fill(testing.io, stream, rb);
        if (n == 0) return error.ClientClosed;
    }
}

fn sendResponse(
    stream: Stream,
    hs: *tls.ServerHandshake,
    request: []const u8,
    out: []u8,
) !void {
    if (!mem.startsWith(u8, request, "GET ")) return error.UnexpectedRequest;
    const rec = try hs.sendApplicationData(response, out);
    try tls.io.writeAll(testing.io, stream, rec);
    hs.completeWrite();
    const close = try hs.sendAlert(.close_notify, out);
    try tls.io.writeAll(testing.io, stream, close);
    hs.completeWrite();
}

// RFC 8446 §4.7.2 — tls server requiring client auth, exercised against an
// `openssl s_client -cert -key` peer. The server uses
// insecure_no_client_chain_anchor so the self-signed openssl client cert is
// accepted without a trust bundle; the CertificateVerify still proves key
// possession. Reuses one cipher suite (AES-128-GCM) for the smoke.
fn runServerClientAuthSuite(
    arena: Allocator,
    client_cert_path: []const u8,
    client_key_path: []const u8,
) !void {
    var listener: Listener = try .init();
    defer listener.deinit();

    var args: ServerAuthArgs = .{};
    const thread: std.Thread = try .spawn(.{}, serverClientAuthThread, .{ &listener, &args });

    const peer = driveCertPeer(arena, client_cert_path, client_key_path, listener.port);
    listener.cancel();
    thread.join();
    const outcome = try peer;

    if (!outcome.exited_ok) return error.OpenSslClientFailed;
    if (args.failure) |err| if (err != error.ClientClosed) return err;
    if (!outcome.saw_response) return error.NoServerResponse;
}

const ServerAuthArgs = struct {
    failure: ?anyerror = null,
};

fn serverClientAuthThread(listener: *Listener, args: *ServerAuthArgs) void {
    serveClientAuthOn(listener) catch |err| {
        args.failure = err;
    };
}

fn serveClientAuthOn(listener: *Listener) !void {
    const stream = try listener.server.accept(testing.io);
    defer stream.close(testing.io);
    try serveClientAuth(stream);
}

fn driveCertPeer(
    arena: Allocator,
    client_cert_path: []const u8,
    client_key_path: []const u8,
    port: u16,
) !PeerOutcome {
    var child = try startClientWithCert(arena, client_cert_path, client_key_path, port);
    return drivePeer(&child);
}

fn serveClientAuth(stream: Stream) !void {
    const server_keypair: tls.x25519.KeyPair = try .generate();
    var server_random: tls.Random = .empty;
    entropy.fill(&server_random.data);

    const supported = [_]tls.CipherSuite{.aes_128_gcm_sha256};
    var signer: tls.signature.PrivateKey = try .fromP256Scalar(server_scalar[0..32]);
    defer signer.deinit();
    var leaf_key_storage: [tls.ServerHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ServerHandshake = .init(
        .{
            .supported_suites = &supported,
            .alpn_protocols = &.{alpn_protocol},
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
            .credentials = .{ .single = try .init(.init(&.{server_cert_der}), signer.signer()) },
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = server_random,
            .leaf_key_storage = &leaf_key_storage,
        },
    );
    defer hs.deinit();

    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);
    var out: [32768]u8 = undefined;
    clientAuthRecords(&hs, stream, &rb, &out) catch |err| {
        sendBestEffortAlert(&hs, stream, err, &out);
        return err;
    };
}

/// The handshake and request loop of `serveClientAuth`. See `serveRecords`.
fn clientAuthRecords(
    hs: *tls.ServerHandshake,
    stream: Stream,
    rb: *tls.RecordBuffer,
    out: *[32768]u8,
) !void {
    while (!hs.isConnected()) {
        const n = try tls.io.fill(testing.io, stream, rb);
        if (n == 0) return error.ClientClosed;
        while (try rb.next()) |record| {
            const ev = try hs.handleRecord(record, out);
            switch (ev) {
                .write => |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                    if (try hs.sendServerFlight(out)) |flight| {
                        try tls.io.writeAll(testing.io, stream, flight);
                        hs.completeWrite();
                    }
                },
                .key_update => |ku| {
                    if (ku.response) |w| {
                        try tls.io.writeAll(testing.io, stream, w);
                        hs.completeWrite();
                    }
                },
                .none => {},
                .application_data => |data| {
                    if (!hs.isConnected()) return error.UnexpectedDuringHandshake;
                    return sendResponse(stream, hs, data, out);
                },
                .closed => return error.UnexpectedDuringHandshake,
                // Tickets are server-issued (RFC 8446 §4.6.1).
                .new_session_ticket => return error.UnexpectedDuringHandshake,
            }
        }
    }

    while (true) {
        const n = try tls.io.fill(testing.io, stream, rb);
        if (n == 0) return error.ClientClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, out)) {
            .application_data => |data| return sendResponse(stream, hs, data, out),
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .closed => return,
            .none => {},
            // Tickets are server-issued (RFC 8446 §4.6.1).
            .new_session_ticket => return error.UnexpectedServerEvent,
        };
    }
}

fn startClientWithCert(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
    port: u16,
) !Child {
    const port_str = try arena.print("{d}", .{port});
    const connect_to = try arena.print("{s}:{s}", .{ host, port_str });
    const argv = &.{
        "openssl",                "s_client",
        "-tls1_3",                "-connect",
        connect_to,               "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-alpn",
        alpn_protocol,            "-cert",
        cert_path,                "-key",
        key_path,                 "-quiet",
    };
    return std.process.spawn(testing.io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
}

// RFC 8446 §4.7.2 — tls client presenting credentials to `openssl s_server
// -Verify -CAfile`. The client reuses the self-signed ECDSA fixture as its
// client certificate; the CAfile is the fixture cert PEM (self-signed = its
// own CA). The client skips server chain validation (insecure_no_chain_anchor)
// since the openssl s_server uses a generated self-signed cert.
fn runClientAuthClientSuite(
    arena: Allocator,
    server_cert_path: []const u8,
    server_key_path: []const u8,
    client_ca_path: []const u8,
    credential: ServerCredential,
) !void {
    const port = try freePort();
    var child = try startServerVerify(
        arena,
        server_cert_path,
        server_key_path,
        client_ca_path,
        port,
    );
    defer killChild(&child);
    // Give s_server a moment to bind.
    const stream = try connectWithRetry(port);
    defer stream.close(testing.io);
    try clientInteropWithCreds(stream, credential);
}

fn startServerVerify(
    arena: Allocator,
    cert_path: []const u8,
    key_path: []const u8,
    ca_path: []const u8,
    port: u16,
) !Child {
    const port_str = try arena.print("{d}", .{port});
    const argv = &.{
        "openssl",                "s_server",
        "-tls1_3",                "-ciphersuites",
        "TLS_AES_128_GCM_SHA256", "-key",
        key_path,                 "-cert",
        cert_path,                "-port",
        port_str,                 "-www",
        "-alpn",                  alpn_protocol,
        "-Verify",                "1",
        "-CAfile",                ca_path,
        "-quiet",
    };
    return std.process.spawn(testing.io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

fn clientInteropWithCreds(stream: Stream, credential: ServerCredential) !void {
    const kp: tls.x25519.KeyPair = try .generate();
    var random: tls.Random = .empty;
    entropy.fill(&random.data);

    var client_signer = switch (credential) {
        .ecdsa_p256 => try tls.signature.PrivateKey.fromP256Scalar(server_scalar[0..32]),
        .mldsa65 => try tls.signature.PrivateKey.fromPem(
            .mldsa65,
            fixtures.mldsa65_leaf_key_pem,
        ),
        .ed25519 => return error.UnsupportedCredential,
    };
    defer client_signer.deinit();
    const client_cert_der = switch (credential) {
        .ecdsa_p256 => server_cert_der,
        .mldsa65 => &fixtures.mldsa65_client_der,
        .ed25519 => return error.UnsupportedCredential,
    };
    var leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    var hs: tls.ClientHandshake = .init(.{
        .keypairs = try .init(kp),
        .host_name = "localhost",
        .now_sec = 0,
        .random = random,
        .insecure_no_chain_anchor = true,
        .alpn_protocols = &.{alpn_protocol},
        .credentials = try .init(.init(&.{client_cert_der}), client_signer.signer()),
        .leaf_key_storage = &leaf_key_storage,
    });
    defer hs.deinit();

    var out: [32768]u8 = undefined;
    var storage: tls.RecordBuffer.Storage = .empty;
    var rb: tls.RecordBuffer = .init(&storage.buffer);

    try tls.io.writeAll(testing.io, stream, try hs.start(&out));
    hs.completeWrite();

    while (!hs.isConnected()) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) return error.ServerClosed;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out)) {
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .application_data,
            .closed,
            .new_session_ticket,
            => return error.UnexpectedDuringHandshake,
            .none => {},
        };
    }
    try testing.expectEqualStrings(alpn_protocol, hs.selectedAlpnProtocol().?);

    const request = try hs.sendApplicationData("GET / HTTP/1.0\r\n\r\n", &out);
    try tls.io.writeAll(testing.io, stream, request);
    hs.completeWrite();

    while (true) {
        const n = try tls.io.fill(testing.io, stream, &rb);
        if (n == 0) break;
        while (try rb.next()) |record| switch (try hs.handleRecord(record, &out)) {
            .application_data => |data| if (mem.startsWith(u8, data, "HTTP/1.0 200")) return,
            .write => |w| {
                try tls.io.writeAll(testing.io, stream, w);
                hs.completeWrite();
            },
            .key_update => |ku| {
                if (ku.response) |w| {
                    try tls.io.writeAll(testing.io, stream, w);
                    hs.completeWrite();
                }
            },
            .new_session_ticket => {},
            .none => {},
            .closed => return error.ServerClosedBeforeResponse,
        };
    }
    return error.NoHttpResponse;
}

/// Write the self-signed ECDSA fixture certificate (&fixtures.server_ecdsa_cert_der)
/// as a PEM file so `openssl s_server -Verify -CAfile` trusts the tls client's
/// client certificate (the fixture is self-signed, so it is its own CA).
fn writeFixtureCertPem(arena: Allocator, pem_path: []const u8) !void {
    return writeCertPem(arena, pem_path, server_cert_der);
}

fn writeCertPem(arena: Allocator, pem_path: []const u8, der: []const u8) !void {
    // PEM is base64 of the DER wrapped in BEGIN/END CERTIFICATE lines.
    const enc = std.base64.standard.Encoder;
    const b64_len = enc.calcSize(der.len);
    // ML-DSA leaves encode to several kilobytes; the arena is already here.
    const encoded = enc.encode(try arena.alloc(u8, b64_len), der);

    const pem = try arena.print(
        "-----BEGIN CERTIFICATE-----\n{s}\n-----END CERTIFICATE-----\n",
        .{encoded},
    );
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = pem_path, .data = pem });
}

fn writeKeyPem(pem_path: []const u8, pem: []const u8) !void {
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = pem_path, .data = pem });
}

fn sendBestEffortAlert(
    hs: *tls.ServerHandshake,
    stream: Stream,
    err: anyerror,
    out: []u8,
) void {
    const description = tls.alert.alertForError(err) orelse return;
    const alert_record = hs.sendAlert(description, out) catch return;
    tls.io.writeAll(testing.io, stream, alert_record) catch return;
}

/// A port no process holds, for a peer that binds it a moment later. The
/// kernel assigns it, so concurrent test runs get different ports. The peer
/// may lose the tiny race to another process between release and bind;
/// `connectWithRetry` then fails fast instead of blocking.
fn freePort() !u16 {
    const addr: IpAddress = try .parse(host, 0);
    var server = try addr.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    return server.socket.address.getPort();
}

fn connectWithRetry(port: u16) !Stream {
    const addr: IpAddress = try .parse("127.0.0.1", port);
    for (0..100) |_| {
        return addr.connect(testing.io, .{ .mode = .stream }) catch {
            sleep20ms();
            continue;
        };
    }
    return error.ServerNeverCameUp;
}

fn tmpDirPath(arena: Allocator, tmp: anytype) ![]const u8 {
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &path_buf);
    return arena.dupe(u8, path_buf[0..len]);
}

fn killChild(child: *Child) void {
    child.kill(testing.io);
}

fn waitChild(child: *Child) !Child.Term {
    return child.wait(testing.io);
}

fn exitedZero(term: Child.Term) bool {
    return term == .exited and term.exited == 0;
}

fn writeFileAll(file: anytype, bytes: []const u8) !void {
    var writer_buf: [1024]u8 = undefined;
    var writer = file.writer(testing.io, &writer_buf);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn readFileAll(file: anytype, buf: []u8) !usize {
    var reader_buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(testing.io, &reader_buf);
    var total: usize = 0;
    while (total < buf.len) {
        const n = try reader.interface.readSliceShort(buf[total..]);
        if (n == 0) break;
        total += n;
    }
    return total;
}

fn closeFile(file: anytype) void {
    file.close(testing.io);
}

fn sleep20ms() void {
    testing.io.sleep(.fromNanoseconds(20 * std.time.ns_per_ms), .awake) catch return;
}
