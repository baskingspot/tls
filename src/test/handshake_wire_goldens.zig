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
const assert = std.debug.assert;
const print = std.debug.print;
const testing = std.testing;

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
                "16030300ed010000e9030300000000000000000000000000000000000000000000" ++
                "00000000000000000000000006130113021303010000ba002b0003020304000a00" ++
                "060004001d0017000d00120010040305030804080508070904090509060032001a" ++
                "0018040105010601040305030804080508060807090409050906002d0002010100" ++
                "33006b0069001d0020ad908a8a708aca07588cda7c4ed3e44d4966a80a9abb2f1e" ++
                "4bbac53c67414e340017004104d797737d4081542dfe111a9a6cba6a52e91118f2" ++
                "7a814f8e831e8f72d5165f9308da9652224eaf39f459098b545d520900d372da6e" ++
                "73cf33c4032a8264e7bae4";
            const server_hello =
                "160303005a02000056030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100002e00330024001d0020f68b05ba03f7185e1b" ++
                "a88878682f8dd0b15158f6050889c9481d79c2d7d2fa07002b00020304";
            const server_flight =
                "1703030267f1bde2ad73332a0cd88029bd6cc1de54e491b9695dc72c1c6b450ab5" ++
                "29c186a7bbc8f059825206a4e665c6c5338e63883466ccdb817879c11400ad3d00" ++
                "68ad0757ed8c2dcb715947e517897cc899e46a7a7f787b56d38cadd654c11857b3" ++
                "415ccd50703bd8fc991cf87c5079a3049014b14ee6481179333e121ed9994c614f" ++
                "34bf2ac9264c28329d07c32ea9a6cc93af9031c4d6f86f23e2f36deb92784b9c3d" ++
                "b727bddc5c20cc119477396c37ec0fb596f82f59e0d5a4a83af42246dd1b7df39e" ++
                "5433b9b28eb509d80757ff8ecb5ba4fc8ba70c094456972bb24c0d4a63b1cf4a0c" ++
                "3b7b46de2331cf3ed0f56acc2ef403b0ab302c65a89ca891be37f194f51149bac8" ++
                "4471e55fb324207ae9d4a098276ba4261301e9feabfef206eff8f586821ba70541" ++
                "0e1540df3a14684ddf625f6f6781b38d39cfc4a4d38ede4ef91d8561068fc45067" ++
                "d12dee88e69e3b5471b4561cf5f6f0a82b385136f80a7f62203ea1be93787f57cd" ++
                "52f6a43a069849acaa38d333e05a9042b32fdb2b85582001dca955ba009e5a434b" ++
                "e0347d5b193dcd89156e53e7aa49f17d86812a6bb41ab1514c66df93f26414be0c" ++
                "dc992d5fedd59861c3c952b5cb71b9bd3ae16b81c8f63836642ea2ccd835130a00" ++
                "dde86633b5d0fc580df33184cc20335031a10397aa61e21fb41225a785ed77767c" ++
                "2471142d4aa0287f91a897a4716ada95d4170bcde9234c05145c192472b2c4907d" ++
                "9945e7e32fd91eb1e2cb587e41af214492a9e40fec9a60d29d3e228c236fdd8643" ++
                "b611b12b89c8dbd8088c2516a263ac6d380079f3fdc1b7f53b8de00799111d0ccf" ++
                "88b3445fa44d40c97ae8866b4c7ef5dfdc0742a335348c364b24";
            const client_finished =
                "1703030035b6b4db656c0bd0851fcc6d26fdfc443fd1e11d95d803b746d96f2b4b" ++
                "8925abcbfa918d56b1ecdb10c93f17e21662c52bec54fa4413";
            const server_close_notify =
                "17030300139cc3db052b0fc5600da69a08caee8a2280c324";
            const client_close_notify =
                "1703030013a687ddda02ebfb338932f39866b8ea54feccca";
            const psk_client_hello =
                "160303012601000122030300000000000000000000000000000000000000000000" ++
                "00000000000000000000000006130113021303010000f3002b0003020304000a00" ++
                "060004001d0017000d00120010040305030804080508070904090509060032001a" ++
                "00180401050106010403050308040805080608070904090509060033006b006900" ++
                "1d0020ad908a8a708aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c6741" ++
                "4e340017004104d797737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e" ++
                "8f72d5165f9308da9652224eaf39f459098b545d520900d372da6e73cf33c4032a" ++
                "8264e7bae4002d00020101002a000000290031000c00062c035d829359262a6494" ++
                "00212038d03ca3490a9aab5bd7d7b285fdd0574608464c5c3a2eedfbcdbc39bb7c" ++
                "0de4";
            const early_data =
                "1703030016dea7aad15e586786f3a8426b5aa8f344c55cc781f0e3";
        },
        .p256_approved => struct {
            const client_hello =
                "16030300c3010000bf030300000000000000000000000000000000000000000000" ++
                "000000000000000000000000041301130201000092002b0003020304000a000400" ++
                "020017000d0010000e04030503080408050904090509060032001a001804010501" ++
                "0601040305030804080508060807090409050906002d0002010100330047004500" ++
                "17004104d797737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5" ++
                "165f9308da9652224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7" ++
                "bae4";
            const server_hello =
                "160303007b02000077030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100004f0033004500170041042c2bad3ccb8d8925" ++
                "7282c1b82b0d4016f19c3f5d32c1f8907c943df795472e312dc827c92b69d03023" ++
                "0da8a212793e13209e48d5e6de1d218fd9cd2bae83dfed002b00020304";
            const server_flight =
                "170303026665ef233bd165aa3e88ccac7c5aa2751666ad69f92237c36001a88f06" ++
                "d6803790b4d3e1fffada2251dbe7dadd730d00a3a61bd1c72c82dce9b8d03ce6c6" ++
                "e3c22d6613a20b8a215491583a10626e43bb52c8aaa84ab9613cac42b1ce58ebc6" ++
                "1ec59e01917b187b9f228b31d17ddd3f4ce306880bbfa0611fefcf7e54295aef76" ++
                "c875cf05fe7abeb9f4333dd5c71e4baf1525e9c72b4f8f5647426b03e1cb9656f7" ++
                "54d11868b0ed89b9f5e9375ca1f423181d15b930a22ba1d80c2f15be347aa0f38c" ++
                "9750448886823e7c32ae64a0543ab5edd62c738ed99f15ee63f6b29cd075ff9e45" ++
                "fc3fea2bd933c87ddf80d5ae5615263153a060f6b2e29c4c1f79ea5a20b35db093" ++
                "2952a2baf517b2ea9722d5843f426cf8a90c11869edb14ad6cc5d097007600c7c5" ++
                "9122d947fd179de462966fff4aec9606c6b015dcb44bb0ebf14cfe25960e0ce654" ++
                "cc4c5534b4405076de879ee94b4ce9e796561a412f2e53f15430126cd560b36cb6" ++
                "cd4cbea5b8b983b3451fc4c4b43b58cb8bda8cba022729f165f96ee6d9ee275677" ++
                "310d629b6f7f030f8b5634c7abf140ff0835aa8a8a275d02e9759e51b6cff899af" ++
                "bb0e7e83aaefa50709ff6b26fef4b042bdb12f43128f48286c0c55d08e97a8bf68" ++
                "4c26ce1919e90c08975886d4139b0e0c1ad080109b4ac4d38efd8da31d78d63c89" ++
                "ae3c40e9ea98bc88fca4bc0675e4543ba3a0e2c9919737e36996eabc3e3e7ef0ef" ++
                "ab591ddaff7de164d4a4c0af0e50def95705f8f763c3718a7345b98656944b8ae9" ++
                "843bd85ae1e4e44a4af2795b14c12d225550554b7bb18cec642a11ebe7f8190c00" ++
                "d1746d7ce0e3f9365940e764fe7bc83caa263c1176aae37a7c";
            const client_finished =
                "170303003538d74b0328a062ff588675921e0bdecb74bf684467a34d6872a18935" ++
                "ee08b1f5accac532ee5baa86dddde6cfc302d6c04c3f27e30c";
            const server_close_notify =
                "1703030013b074adee34cebde7bb5594300e71c436e1fb43";
            const client_close_notify =
                "17030300137366578a6b751e296a900045b8ee74c21e0455";
            const psk_client_hello =
                "16030300fc010000f8030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000000413011302010000cb002b0003020304000a000400" ++
                "020017000d0010000e04030503080408050904090509060032001a001804010501" ++
                "06010403050308040805080608070904090509060033004700450017004104d797" ++
                "737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da96" ++
                "52224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7bae4002d0002" ++
                "0101002a000000290031000c00062c035d829359262a649400212043b79b82929c" ++
                "02cf55312c2ce4416dcb69eff0c6c1a82828ccb91e08d1067f80";
            const early_data =
                "1703030016abc988af0fd64ca267986c7a79fdefa011dd14b26fbc";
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

var golden_leaf_key_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;

fn goldenClient(keypairs: tls.KeyPairs) tls.ClientHandshake {
    var client: tls.ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .leaf_key_storage = &golden_leaf_key_storage,
        // The pinned bytes need a keypair the test can reproduce. The
        // default hybrid policy generates its ML-KEM key from the backend
        // RNG inside `start`, so a post-quantum first flight is not
        // byte-reproducible from fixed inputs and cannot be pinned here.
        .hybrid = .empty,
    });
    // The pinned transcript is about the record path, not the trust store, and
    // `host_name = null` already disables the reference-identity check.
    client.core.policy.insecure_no_chain_anchor = true;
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
        .credentials = .{ .single = try .init(
            .init(&.{fixtures.server_ecdsa_cert_der[0..]}),
            signer.signer(),
        ) },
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
        .age_ms = 0,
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
