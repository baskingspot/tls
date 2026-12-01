//! Deterministic wire goldens for the handshake and connected record path.
//!
//! Every record pinned here comes from a transcript whose randomness is fixed:
//! keypairs from constant seeds, all-zero ClientHello and ServerHello randoms,
//! and RFC 6979 deterministic ECDSA for CertificateVerify (#82). Nothing on
//! the path draws entropy, so the bytes reproduce on any host and the pins are
//! exact rather than hashed — a moved byte shows up as a readable hex diff.
//!
//! Why these records: the connected record path is shared code
//! (`handshake.zig`) behind two handshake engines and the extracted
//! `EstablishedSession`. Extracting it, reshaping the event types, or moving
//! alert encoding must leave the wire untouched, and only a byte-for-byte pin
//! catches a change that still round-trips through our own parser.
//!
//! Coverage limit: one cipher suite (each table's first negotiated match) and
//! one first-flight key exchange group per capability table. The pinned
//! tables are the full one (X25519 share, three suites) and the NIST-approved
//! one (P-256 share, AES-GCM only, #199). A lane whose table is neither — for
//! example a table that offers X25519 under an approved policy — skips rather
//! than pinning a shape these constants do not describe. RFC 8448 §3 and the
//! OpenSSL interop suite remain the cross-implementation evidence; these
//! goldens are the intra-engine regression gate.
const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const print = std.debug.print;

const fixtures = @import("fixtures");
const tls = @import("../root.zig");

const frame = tls.frame;

/// Which pinned capability table this lane's first flight matches.
const Profile = enum { x25519_full, p256_approved };

/// The pinned profile for this build, or a skip when the capability table is
/// not one the constants below were captured on. Silence would be worse than a
/// skip: a golden that quietly never runs is not a gate.
fn pinnedProfile() error{SkipZigTest}!Profile {
    const offers_x25519 = comptime tls.capabilities.supportsGroup(.client, .x25519);
    if (tls.capabilities.approved_only) {
        if (offers_x25519) return error.SkipZigTest;
        return .p256_approved;
    }
    if (!offers_x25519) return error.SkipZigTest;
    return .x25519_full;
}

/// The pinned hex for one profile. Both tables were captured with the same
/// keypairs, so only the first-flight group and the offered suite list differ.
fn Goldens(comptime profile: Profile) type {
    return switch (profile) {
        .x25519_full => struct {
            const client_hello =
                "16030300df010000db030300000000000000000000000000000000000000000000" ++
                "00000000000000000000000006130113021303010000ac002b0003020304000a00" ++
                "060004001d0017000d000a00080403050308040805003200140012040105010601" ++
                "040305030804080508060807002d000201010033006b0069001d0020ad908a8a70" ++
                "8aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c67414e340017004104d7" ++
                "97737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da" ++
                "9652224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7bae4";
            const server_hello =
                "160303005a02000056030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100002e00330024001d0020f68b05ba03f7185e1b" ++
                "a88878682f8dd0b15158f6050889c9481d79c2d7d2fa07002b00020304";
            const server_flight =
                "17030302664abae78be13a8c7fb21bde147cd6bb237ca09e082c7bb5cb0e198bc7" ++
                "21554003ebc5077bbb62dfe4917f30eb18ac2cf1caf880dc7a79528b9f4d79912e" ++
                "2e3763ab91385d37a5763ce34ade2bac074d338c8aee94ea08e57b8ad532bea848" ++
                "72bab73007a160b03da1a1effda5f9f02439cf153213fbd82a0b230b5aa0f0a51f" ++
                "e179e60294fc7f737b9388e764ece7586af5d80dd57e5186552d15e89261e06d7d" ++
                "6a3e03aa6d2d95d77206726a43b542677356cac6ef0ca8b8e5c83f4b437fc6ac6d" ++
                "10bc17b7ad53f04719373da62e6fec1251e857c58293183f2782e2f33c63b2d141" ++
                "9b237a8dba95bd9fea70e4fbd2dbe49e301dee8076da83008cf90ce9211a23f35f" ++
                "6fa36b5cdcdb1bd46185856cb2e68ba89bd5f59c91c1b4a3b713401f304453ea80" ++
                "83a9778a43b325007d7d6138293194de4e731ea50d14a2314ba985019854fd058f" ++
                "0f197509d3ca52e17a3c7fe47cf44a03fe575e9abb125f7000f7d05c5142246325" ++
                "57be1bf2e54f0876be912c23187413d316d773523568edd11b0ae3c7ab7ec6eb44" ++
                "ef129a3f54008fbf1220fe6515e125aff4bb70079351e73adddc96dd769c9ca7c0" ++
                "94bbcc7b3491c60377fe757e1b304fff51db67ec2ebd24497fb4df91cd63a1de09" ++
                "400406b8c17e35673527d33220aaadf2dbc5ffe1896d415efad426b1b35834bbee" ++
                "e5bced849a8b02d9bc0c68830f05a4bda965864652ed97eeafb4d4a35aca52427d" ++
                "cc6c3c5a52568920a18fa1005c22ebf56514629f6b7311ef32bf046eff3cf19c8d" ++
                "0dc83b4b34c328f849a08c7cd170853e2245fdaa2fd2484f47067ed580fb8d1944" ++
                "31a7ad4b9d21f3097652efb3bfdf66afc26cd77da449a9ff06";
            const client_finished =
                "17030300357420f9cecd6d9d9128dcf6fbdc5fd572e8436a2456095df35155a6b3" ++
                "ca4de4622a49663c3c9e061eda26bf53610f24da84d9cfdcdc";
            const server_close_notify =
                "1703030013715fc7400cdc3b88c1a47b7b26dc96fe87235e";
            const client_close_notify =
                "1703030013bb84bfc807683ca1d0b714bf71c38365229266";
            const psk_client_hello =
                "160303011801000114030300000000000000000000000000000000000000000000" ++
                "00000000000000000000000006130113021303010000e5002b0003020304000a00" ++
                "060004001d0017000d000a00080403050308040805003200140012040105010601" ++
                "0403050308040805080608070033006b0069001d0020ad908a8a708aca07588cda" ++
                "7c4ed3e44d4966a80a9abb2f1e4bbac53c67414e340017004104d797737d408154" ++
                "2dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da9652224eaf39" ++
                "f459098b545d520900d372da6e73cf33c4032a8264e7bae4002d00020101002a00" ++
                "0000290031000c00062c035d829359262a6494002120fb3dbe000feefef7b572c6" ++
                "3b33be79d7ed0a395af953b8c0d245f0fe15347e89";
            const early_data =
                "17030300163970026c19e84f302b5b0bdfd7c0de4295db7f64415c";
        },
        .p256_approved => struct {
            const client_hello =
                "16030300b7010000b3030300000000000000000000000000000000000000000000" ++
                "000000000000000000000000041301130201000086002b0003020304000a000400" ++
                "020017000d000a0008040305030804080500320014001204010501060104030503" ++
                "0804080508060807002d000201010033004700450017004104d797737d4081542d" ++
                "fe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da9652224eaf39f4" ++
                "59098b545d520900d372da6e73cf33c4032a8264e7bae4";
            const server_hello =
                "160303007b02000077030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100004f0033004500170041042c2bad3ccb8d8925" ++
                "7282c1b82b0d4016f19c3f5d32c1f8907c943df795472e312dc827c92b69d03023" ++
                "0da8a212793e13209e48d5e6de1d218fd9cd2bae83dfed002b00020304";
            const server_flight =
                "1703030267d488966a4d2813fdd7ae285d6319d9c010b487a80a6cfe66c17920ee" ++
                "398618f57a3bcf0a3184136077b865eb69439c8e0fffdf953b111f142b79cf5081" ++
                "94a7930cab0c1e473420dc64cf15a88df08fe80448e2548d7917d22e7742c7bc62" ++
                "280f0dd1f0de763d37d3341af3e0511e51ba45202a56cca2347972ba40a28a4a36" ++
                "3edd7b5a489e376f2e3c37c0938ee4801516b1be22b008e8de112b81c66ad6e602" ++
                "702539303acd0f43ce66ae13a27338af67647eecd01f9a7650dba307c71f258a3d" ++
                "d8e725073d90a98f8a851ae19f1cc45dfd4cbc6ad007970e84c2f66469f2716173" ++
                "3aa985241bae74a94af283bfe5f14a384105a7af3a8a49d0624e2d3740e56cddc6" ++
                "d8bdf86b1e4403504682fc4bd6ade45d52622a795b918ffe5ffd477b28106865ec" ++
                "33a35dae19d1d200b3a82b84d3883d1918b6800a23b2ec300e926e6e80ec700f72" ++
                "526d3edc970ccc063731f9d0a6a6e8095893cdfb7af7a44e67dc484bbb33f5f401" ++
                "e6b28a484902573383cdd046876359a42cb6b084329b10c0326e6231d739e02576" ++
                "a5bc71131e831553a4d39e2b7432a06a98c70a78ff1c2448e059f0d626831ecb7d" ++
                "338a80ebe929008edbbb84e310232d907a135276bdae8dcf2e50773ed7ca6abd36" ++
                "5a870708d6cf70e88e9269feed28d84e97ea4570a8fa92c58d48b6c0fd19f3d09b" ++
                "b330091e6dddd1584b8e1efaa786e4f836f1fd448b6f8ed0e446bd1b56091559b1" ++
                "60be68c20555ab9a2447e81ba42fd9d4fa747cf8bda6dafedc9091952897268e8a" ++
                "3438b3100128201c9fb1adf54dcaf856d50c538d9a0b78a72e5e0e20ab5762777f" ++
                "1aa532021d262f3fad12cdb685abd81ed76d2b436d6fe9902d9c";
            const client_finished =
                "1703030035c8d93884bf230c06b1dd2b81b4dd2fd443ae3d189911ce9ee1794c46" ++
                "8b50b4d80dc45c0f6c993e543eca65c70d7864281512f150ad";
            const server_close_notify =
                "1703030013993cadb734474b19ba9d948cbeff8a42bc6429";
            const client_close_notify =
                "1703030013e2925a545580b763f732dfb15cffd17524926c";
            const psk_client_hello =
                "16030300f0010000ec030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000000413011302010000bf002b0003020304000a000400" ++
                "020017000d000a0008040305030804080500320014001204010501060104030503" ++
                "08040805080608070033004700450017004104d797737d4081542dfe111a9a6cba" ++
                "6a52e91118f27a814f8e831e8f72d5165f9308da9652224eaf39f459098b545d52" ++
                "0900d372da6e73cf33c4032a8264e7bae4002d00020101002a000000290031000c" ++
                "00062c035d829359262a649400212028501d6e321f7fb80af6f33690e927769207" ++
                "1cfe8e50de1a4fd4462c90998e80";
            const early_data =
                "170303001625efe9e0b266a677fc5c99fefa4967d16d75f93d93b8";
        },
    };
}

/// Compare one record against its pinned hex. `expected_hex` is comptime, so
/// the decode buffer is exactly the pinned length and a truncated constant
/// cannot silently compare a prefix.
///
/// A mismatch prints the actual record as hex. The point of these pins is that
/// someone re-derives a constant after deciding the wire change is correct, and
/// a slice dump of a 600-byte record is not pasteable.
fn expectWire(actual: []const u8, comptime expected_hex: []const u8) !void {
    var storage: [expected_hex.len / 2]u8 = undefined;
    const expected = try std.fmt.hexToBytes(&storage, expected_hex);
    if (std.mem.eql(u8, expected, actual)) return;

    // Every pinned record fits. The bound keeps a failure to one readable
    // print; `assert` alone would vanish in the release-mode suites.
    var encoded: [2 * 1024]u8 = undefined;
    assert(actual.len <= encoded.len / 2);
    const len = @min(actual.len, encoded.len / 2);
    const digits = "0123456789abcdef";
    for (actual[0..len], 0..) |byte, i| {
        encoded[2 * i] = digits[byte >> 4];
        encoded[2 * i + 1] = digits[byte & 0x0f];
    }
    print(
        "wire golden mismatch\n  expected {d} bytes: {s}\n  actual   {d} bytes: {s}\n",
        .{ expected.len, expected_hex, actual.len, encoded[0 .. 2 * len] },
    );
    return error.WireGoldenMismatch;
}

/// Fixed client keypairs for the pinned transcript.
fn goldenClientKeyPairs() !tls.KeyPairs {
    var keypairs: tls.KeyPairs = try .init(try .generateDeterministic(.init(@splat(0x51))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0x53)));
    return keypairs;
}

/// Fixed server config for the pinned transcript.
fn goldenServerConfig() !tls.ServerHandshake.Config {
    var keypairs: tls.KeyPairs = try .init(try .generateDeterministic(.init(@splat(0x52))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0x54)));
    return .{ .keypairs = keypairs, .random = .zero };
}

fn goldenClient(keypairs: tls.KeyPairs) tls.ClientHandshake {
    var client: tls.ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    // The pinned transcript is about the record path, not the trust store, and
    // `host_name = null` already disables the reference-identity check.
    client.policy.insecure_no_chain_anchor = true;
    return client;
}

/// A fixed P-256 credential under RFC 6979 deterministic nonces, so the
/// CertificateVerify signature — and therefore the whole flight — is
/// byte-reproducible.
fn goldenSigner() !tls.signature.PrivateKey {
    var signer: tls.signature.PrivateKey =
        try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    signer.nonce_mode = .deterministic;
    return signer;
}

/// Emit and pin the first flight. RFC 8446 §4.1.2 (ClientHello), §4.1.3
/// (ServerHello), §4.3.2-§4.4.4 (the authenticated server flight), §4.4.4
/// (client Finished), §6.1 (close_notify).
fn runFullHandshake(comptime profile: Profile) !void {
    const G = Goldens(profile);

    var client_keypairs = try goldenClientKeyPairs();
    defer client_keypairs.secureZero();
    var client: tls.ClientHandshake = goldenClient(client_keypairs);
    defer client.deinit();

    var signer = try goldenSigner();
    defer signer.deinit();
    var server: tls.ServerHandshake = .init(.{
        .credentials = .{ .single = .{
            .chain = .init(&.{fixtures.server_ecdsa_cert_der[0..]}),
            .signer = signer.signer(),
        } },
    }, try goldenServerConfig());
    defer server.deinit();

    var cbuf: [4096]u8 = undefined;
    var sbuf: [4096]u8 = undefined;
    var finbuf: [256]u8 = undefined;
    var flight_copy: [4096]u8 = undefined;

    const ch = try client.start(&cbuf);
    client.completeWrite();
    try expectWire(ch, G.client_hello);

    const sh = try server.acceptClientHello(ch, &sbuf);
    try expectWire(sh, G.server_hello);
    try client.processServerHello(sh[frame.header_len..]);

    const flight = (try server.sendServerFlight(&sbuf)).?;
    // The client decrypts its copy in place, so pin from a copy the record path
    // never touches.
    @memcpy(flight_copy[0..flight.len], flight);
    try expectWire(flight_copy[0..flight.len], G.server_flight);
    server.completeWrite();

    const finished = switch (try client.handleRecord(flight_copy[0..flight.len], &finbuf)) {
        .write => |bytes| bytes,
        else => return error.UnexpectedClientEvent,
    };
    client.completeWrite();
    try expectWire(finished, G.client_finished);

    try server.processClientFinished(finbuf[0..finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());

    // Both engines are now on application keys with sequence number zero, so
    // these two records pin the connected alert path (§6.1) on each side.
    try expectWire(try server.sendAlert(.close_notify, &sbuf), G.server_close_notify);
    try expectWire(try client.sendAlert(.close_notify, &cbuf), G.client_close_notify);
}

/// Emit and pin the 0-RTT client flight: the PSK ClientHello (RFC 8446
/// §4.2.11) and one early-data record under client_early_traffic_secret
/// (§4.2.10, §7.1).
fn runPskFlight(comptime profile: Profile) !void {
    const G = Goldens(profile);

    var client_keypairs = try goldenClientKeyPairs();
    defer client_keypairs.secureZero();
    var client: tls.ClientHandshake = goldenClient(client_keypairs);
    defer client.deinit();

    // Fixed ticket material: the identity and PSK are opaque to the encoder,
    // and the binder is computed over the pinned ClientHello prefix.
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    const psk: [32]u8 = @splat(0x5c);
    var ticket: tls.ClientHandshake.SessionTicket = .init(
        0x262a6494,
        7200,
        .aes_128_gcm_sha256,
        4096,
    );
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var cbuf: [4096]u8 = undefined;
    var ebuf: [4096]u8 = undefined;

    const ch = try client.startWithPsk(&cbuf, .{ .resumption = .{
        .ticket = &ticket,
        .early_data = .offer,
    } });
    client.completeWrite();
    try expectWire(ch, G.psk_client_hello);

    try expectWire(try client.sendEarlyData("early", &ebuf), G.early_data);
}

/// RFC 8446 §6 — before handshake keys exist, an alert is a plaintext record.
fn runPlaintextAlert() !void {
    var client_keypairs = try goldenClientKeyPairs();
    defer client_keypairs.secureZero();
    var client: tls.ClientHandshake = goldenClient(client_keypairs);
    defer client.deinit();

    var out: [64]u8 = undefined;
    try expectWire(try client.sendAlert(.decode_error, &out), "15030300020232");
}

// RFC 8446 §4.1.2 — a ClientHello from fixed key material and an all-zero
// random is a fixed record.
test "wire goldens: client first flight" {
    const profile = try pinnedProfile();
    switch (profile) {
        inline else => |tag| {
            const G = Goldens(tag);
            var client_keypairs = try goldenClientKeyPairs();
            defer client_keypairs.secureZero();
            var client: tls.ClientHandshake = goldenClient(client_keypairs);
            defer client.deinit();

            var out: [4096]u8 = undefined;
            try expectWire(try client.start(&out), G.client_hello);
        },
    }
}

// RFC 8446 §4.1.3-§4.4.4 — the authenticated flight, the client Finished, and
// both connected alerts, end to end over one deterministic transcript.
test "wire goldens: full handshake record sequence" {
    const profile = try pinnedProfile();
    switch (profile) {
        inline else => |tag| try runFullHandshake(tag),
    }
}

// RFC 8446 §4.2.10, §4.2.11, §7.1 — the resumption ClientHello and one 0-RTT
// record under the early traffic secret.
test "wire goldens: PSK ClientHello and early data" {
    const profile = try pinnedProfile();
    switch (profile) {
        inline else => |tag| try runPskFlight(tag),
    }
}

// RFC 8446 §6 — an alert before handshake keys is a plaintext record.
test "wire goldens: plaintext alert" {
    try runPlaintextAlert();
}
