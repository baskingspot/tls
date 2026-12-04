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
                "16030300e1010000dd030300000000000000000000000000000000000000000000" ++
                "00000000000000000000000006130113021303010000ae002b0003020304000a00" ++
                "060004001d0017000d000c000a0403050308040805080700320014001204010501" ++
                "0601040305030804080508060807002d000201010033006b0069001d0020ad908a8a" ++
                "708aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c67414e340017004104" ++
                "d797737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308" ++
                "da9652224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7bae4";
            const server_hello =
                "160303005a02000056030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100002e00330024001d0020f68b05ba03f7185e1b" ++
                "a88878682f8dd0b15158f6050889c9481d79c2d7d2fa07002b00020304";
            const server_flight =
                "170303026721d2bc6d03f401206db231fb1e224cb161097044f7535f5c22be85" ++
                "f2e98fed6c6838f76980ee380c7d1f7c36469b9a1c9fd0b7d5dd8ae2b597e57c" ++
                "1c109fbf1c07b224077efa120c70f0c95e261ea53a955ce6d6e0efb0ba724c36" ++
                "7c768aef833240fbba10eab574636726b421a08519bc2f14b3dc79c645d95239" ++
                "cf49d05ecb6bb430ffe9362aba74358b8e2ba167865c4db0bce97f495d9f1a8f" ++
                "0399ff4a7130b18956a618414de9689377c3bf066038ffae2e84e7e20c145656" ++
                "f9acab61d36f5b010af73ba7e0f90ac1281f62e1b6a46759fab3bc480cd5d9f5" ++
                "ef1f6b8de5161c76429246b80398b0df64acfdb1fee348934ecfe6824074b175" ++
                "aa250d2898ddd4f8ee487fb31aabb497f149c53129aeb4c31d7f17ce1a8f2533" ++
                "072c103104b207abd2b82a7d08d6a176ffa30f7eef9f7f9383b2e02abd17c22e" ++
                "0ef40be34ec6b6b5e3307122885c79f23a2e8e648444f1610cee48e41079ebe2" ++
                "51f0d5abb9d7cf94ec310c5222a24df170d988fe7a1824aedb696e0018332178" ++
                "ee117baa7eaa21a23d6f9f269ceec14169c40be978296d4ded3f37a09334f782" ++
                "1455fc8e52e7237ddb8848a02fae73f38d36856826a73b7489e0acca79eda045" ++
                "81b3d1a26c0b0ce77e8f602909f54f0b66d1421ff0554d5848b11e374399e16b" ++
                "652b86b64a3ffbc57f1eb3307375e6d5b93e1b07030d194028e0f0dede704935" ++
                "ec5fbfbc4fe7f17c8767492eec248e864270afde2d45ef0f8447ed049f6618c3" ++
                "d1621aab780da51a7070234474fb8d96bef795b0d8e872bdf25a9d87fbe980d2" ++
                "7f0423bea8808f2748af08bb97550b0093527f707b37b32c710a23b0ba712b20" ++
                "6616c177813f56e63dbdcbb9";
            const client_finished =
                "1703030035dfdee38b9549f2f1eee25bd5e23e20e70958a27990f070e32724b2" ++
                "6908e114810767d92153799e32f4b57080ac3acffefdac8ab53d";
            const server_close_notify =
                "1703030013fe2108194c23125f1ed3f914f881dc397be1b9";
            const client_close_notify =
                "1703030013e9c6d21f71ca55dba17c8c229ca1f6db911c96";
            const psk_client_hello =
                "160303011a010001160303000000000000000000000000000000000000000000" ++
                "0000000000000000000000000006130113021303010000e7002b000302030400" ++
                "0a00060004001d0017000d000c000a0403050308040805080700320014001204" ++
                "01050106010403050308040805080608070033006b0069001d0020ad908a8a70" ++
                "8aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c67414e340017004104" ++
                "d797737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f93" ++
                "08da9652224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7bae4" ++
                "002d00020101002a000000290031000c00062c035d829359262a649400212091" ++
                "78f16d1cf5503fe9711d9d56a74f36531a27951ba1574d8fd084cc50c74a75";
            const early_data =
                "17030300161927605aa99d92cfa01ea8f7e783a36e8a0f925d1a67";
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
        // The pinned bytes need a keypair the test can reproduce. The
        // default hybrid policy generates its ML-KEM key from the backend
        // RNG inside `start`, so a post-quantum first flight is not
        // byte-reproducible from fixed inputs and cannot be pinned here.
        .hybrid = .empty,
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
