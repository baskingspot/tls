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
                "16030300e7010000e3030300000000000000000000000000000000000000000000" ++
                "00000000000000000000000006130113021303010000b4002b0003020304000a00" ++
                "060004001d0017000d000c000a040305030804080508070032001a001804010501" ++
                "0601040305030804080508060807090409050906002d000201010033006b006900" ++
                "1d0020ad908a8a708aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c6741" ++
                "4e340017004104d797737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e" ++
                "8f72d5165f9308da9652224eaf39f459098b545d520900d372da6e73cf33c4032a" ++
                "8264e7bae4";
            const server_hello =
                "160303005a02000056030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100002e00330024001d0020f68b05ba03f7185e1b" ++
                "a88878682f8dd0b15158f6050889c9481d79c2d7d2fa07002b00020304";
            const server_flight =
                "1703030267eb1718341ba776e53f1ae3c1fd35a8143535e3db4fec495ca87907b7" ++
                "024f9125ccd649b25731aade4b8031366e52cdc2177bc63eb5eeda0eb9f598a970" ++
                "ee9a644805692f3f343132fb7cedb93a923c5f9b800c2d96ebc725d9860036eb57" ++
                "7c0520b8c94c9fd999fc8bbf6e150b252fefefbcc30042a01691b18f0ee574189d" ++
                "3f72dfb7ea65133ef54245787fd034834a88bba14f0fc15e5071a6d34282e9a367" ++
                "07f68ae04d3edb3b42af14013ac6fe6411424692aa3c2f34df0b7df04a49ebcd63" ++
                "4dd02b63c588f9262957e38387a755875d406b6460055a9f6095beabdfc303bccd" ++
                "5589114b7569d0032c7d213132706080a26104ce8a09e961b436e3ac85d79a714f" ++
                "871883cdeb461a5dbee7fbe8de2199985f613093f81c382828af144105f0ee729a" ++
                "c32d8a933c303cc1219798fd9051489f3bed05d68fd194d46e500a3c8f8db7047d" ++
                "6eb2b0c68b4c3a8cb5a246f5d3d0747490d981a151de25b10aac98949406e37aca" ++
                "690dac47af61e00583ff38bfdbc9d1fbc4d729cc3549556b2dc763d014f90389e3" ++
                "163826d437590835a6f7bb43fc4724bb6e866db82fea162d5d620136eaed864293" ++
                "8e7b56cc677af533cf4c8df3f26eeb973847364b2ba33c6ad2e8d7920a6b5a4597" ++
                "bfccfb210f9fa21d3f102a9fdd92c6a01fe4837e7832bbfb81ed68d45de47d7469" ++
                "a7634378c3e278c8a76ea32e2d35372af029f7264f78700a8424baa7647e96d00c" ++
                "099b6fd8076c569f6a10c84179b1a37818d58e05a6837408f3db14944ada9c1ab1" ++
                "2eb60794668e28e8dd77ef5cf45e823189c2ff6f51f149ed386d7c5bd1495474de" ++
                "5637da10337f9e3b068b2c4ba5c5c5c36704fcca0fce3039a24c";
            const client_finished =
                "1703030035dec5097bcc90d32a5c300d9164a472743b014035f2b87d1bf25d4506" ++
                "b381ea9dc27f18ec140f0a0adfa88325dab6790064f0738b4e";
            const server_close_notify =
                "17030300130d1891eecaf35e62f6370071f90c54ec06284a";
            const client_close_notify =
                "1703030013436f936d677aa95a74935e58519c25c545db19";
            const psk_client_hello =
                "16030301200100011c030300000000000000000000000000000000000000000000" ++
                "00000000000000000000000006130113021303010000ed002b0003020304000a00" ++
                "060004001d0017000d000c000a040305030804080508070032001a001804010501" ++
                "06010403050308040805080608070904090509060033006b0069001d0020ad908a" ++
                "8a708aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c67414e3400170041" ++
                "04d797737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f93" ++
                "08da9652224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7bae400" ++
                "2d00020101002a000000290031000c00062c035d829359262a649400212098916f" ++
                "dc555cc5ca6059de8f089fa34560f63a0905d9479698ce8acc1b7a0624";
            const early_data =
                "170303001651006d6a3364a207c0eb40ad81ab79349f61048ac5b9";
        },
        .p256_approved => struct {
            const client_hello =
                "16030300bd010000b9030300000000000000000000000000000000000000000000" ++
                "00000000000000000000000004130113020100008c002b0003020304000a000400" ++
                "020017000d000a000804030503080408050032001a001804010501060104030503" ++
                "0804080508060807090409050906002d000201010033004700450017004104d797" ++
                "737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da96" ++
                "52224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7bae4";
            const server_hello =
                "160303007b02000077030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100004f0033004500170041042c2bad3ccb8d8925" ++
                "7282c1b82b0d4016f19c3f5d32c1f8907c943df795472e312dc827c92b69d03023" ++
                "0da8a212793e13209e48d5e6de1d218fd9cd2bae83dfed002b00020304";
            const server_flight =
                "1703030266f0c31ee256bdca65552144bc23632935170c1f1f866715d2f3447d54" ++
                "16d47c98f0d49664d5b70454de95b7f784137ffeb103ec017cee57566614fc08b6" ++
                "d946565c972007b9359d3a2b7542eb2496c5a81f1261391c030c49a9b322e44db2" ++
                "fde17b15ae863975f9dc78e7494f56920ad0ce3da3f24e7d0f2d6d6b7f655900f6" ++
                "ad4db8fc5c829af48987704181f055b70df3446525ebbdb899a846963517c6bd3a" ++
                "06d876cb52738dbef99416cfd7d0a9ee7c3599310b9b7f4c5d69c2ce47b9dca740" ++
                "e2c72f14bb470a7ad63beacbafd7451ca3aa3eb667c395d1febf2e3dfbe7ffb4d4" ++
                "7b30246dc1e720b23601ff5f4baa568dc6224c427f7dd8d80dca2e0af7ad1a094a" ++
                "95189e1323e2ebdb2946c67c2a8cb79f6c2e5fbeece025b5e97d268f8c885f2be4" ++
                "5437874bf72896624a3f4e073737fd750ddf16ad7e656c6e4eaba72abd127a11d3" ++
                "dcd3e4dd9e1b7e1d1271985a75cf96ce831c6520068f6337e2cd66989e5b8ff6cb" ++
                "a05d93012bcf3660266a05e5bf5d1f9da8fb8575196ccaefa5960d9b513365e581" ++
                "5a74b7216711a3376c788d6a9eb9bc29156996e86b172af27d1e1f5e200f6fabf9" ++
                "efec809426a3d7f50d939a58847211da8fe8042951d15383530e6af2c0ce23522b" ++
                "d57347ebb099b1af93be7aeab4f28c16c37b4f05e72ed3ed8db5f9015bbb0c0863" ++
                "ef79d81831962319cfe331acbfa43238a8a1c374d03e7ab83fbf044ac559aebc66" ++
                "18bf48125f10170465bf5441b62803e1fe405686ee0b71285c3862d95ab3a737de" ++
                "fdb27c223b4a5d79e0451925987dc649ba610ea8d48a1e4d1c9231af57c410ed40" ++
                "d863b06e2c44c6d3d46000d0ea65307ecf1e794fbd87c623ad";
            const client_finished =
                "17030300355cc7d8bfa4e53ddc0e4dda33e81b0202057b7270ca87f7b4e3bb538c" ++
                "0cb7a557be004cfd0c6d3e3e476b1f7fa13544862c61bc6f4b";
            const server_close_notify =
                "1703030013dd8dff8f0696e95b8f1622fa174ba98f161a1e";
            const client_close_notify =
                "17030300134b2552588ef5db59fbae248d7c83bb5a417a30";
            const psk_client_hello =
                "16030300f6010000f2030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000000413011302010000c5002b0003020304000a000400" ++
                "020017000d000a000804030503080408050032001a001804010501060104030503" ++
                "08040805080608070904090509060033004700450017004104d797737d4081542d" ++
                "fe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da9652224eaf39f4" ++
                "59098b545d520900d372da6e73cf33c4032a8264e7bae4002d00020101002a0000" ++
                "00290031000c00062c035d829359262a6494002120c6bbd112f51a245d80aa0c34" ++
                "76b458b8df4c9010cf19ba9975410a45e59ce860";
            const early_data =
                "170303001603e9ccb46596e6135d190ac57424449d7690156f54bb";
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
