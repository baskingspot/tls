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
    // The pinned scheme lists include P-521/SHA-512, which appears only where
    // the compiled fastp engine backs P-521.
    if (!(comptime tls.capabilities.supportsCertificateVerifyScheme(.ecdsa_secp521r1_sha512)))
        return error.SkipZigTest;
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
                "16030300f1010000ed030300000000000000000000000000000000000000000000000000" ++
                "00000000000000000006130113021303010000be002b0003020304000a00060004001d00" ++
                "17000d001400120403050306030804080508070904090509060032001c001a0401050106" ++
                "010403050306030804080508060807090409050906002d000201010033006b0069001d00" ++
                "20ad908a8a708aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c67414e34001700" ++
                "4104d797737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da" ++
                "9652224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7bae4";
            const server_hello =
                "160303005a02000056030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100002e00330024001d0020f68b05ba03f7185e1b" ++
                "a88878682f8dd0b15158f6050889c9481d79c2d7d2fa07002b00020304";
            const server_flight =
                "1703030266d64432413bbd753907a401adfb0619257911ece2b664f465a65feb193824f9" ++
                "cbad35232da1945d91863124de6b680ef5ac4cd3ba3baa72b7d5186a423b236739036321" ++
                "3a2e3a658c4e09c4a0e513721dbdbd9607a6a35eeedc08fd91251c4bf5805c808b89ce08" ++
                "ca70fb9e9ef6e508d4c4ebdd858eaed6b89cbe5554298ba23dade462b570f3cbb664ab33" ++
                "80c740e292d1fc6504af2651726843156462903fe26da40f3bd4f4a0825864fa37691749" ++
                "e360b18db30e62fa397b4e5aa770556c2e1ef29c887e95276cb27f94dc3861a8dd1798ad" ++
                "f3812e737e198fb7751719dc5c38cde64d004552731db2d3b149e2ee9a5a21f40b4bf646" ++
                "0447b3471f63354e786a48192f32acb0312f006a847c151b9054b787d5698092eb5cf1d1" ++
                "d13b0fab1a774a48e4d5a291b0f9e7ba8147d2122e98bfb4d1de418db03337768e25222e" ++
                "ceaa6b80676ef6112cfa95527f60497d6fa72708a4aa60f61a6da816c51435de6f517303" ++
                "f62a3a629e9883dbda7e53cd0b316fe289f1fb13ec108fac5fcdaa259e6454e23fe68d90" ++
                "a6dfb74bb199a53eaa1f034a6c055a8509e4f14c63c57a652c38359812aaac2547a03c63" ++
                "954b129055ef8d4f5feeded34bb40bb7f549b6f396b9fb6cccbde89d7af705ec49d175e1" ++
                "f5201ff389c7c5cea451fc26ef5872d7a74df118783ae38973f1067f624734e17daa939e" ++
                "1c83204f8e61e5c5936091f324db8022b35c7b25e7bf5e22f03ed86b186de2d4091a563e" ++
                "bb96ae9a17016f8ee8319e629da3e6594b03e836e2a90a2ebf6f5347565e3f25a42a4541" ++
                "ab20de6f2aadf8a891601865c1075fa5a1613263e76ed04bd4b486dc563a9d1761356e9c" ++
                "6a63557f564be1";
            const client_finished =
                "170303003509ffa163e40512e5436f55fba597c68fe7d2007dc813e68625037f1bef0a2c" ++
                "4a9c68afe43a537555d9bcb8541841e17c552f3aa68f";
            const server_close_notify =
                "1703030013384572c4485a40cd26b2e67fc9fe84cd34d30a";
            const client_close_notify =
                "17030300134f94a67ce462f8a1dc1b24f534732f91f1bc81";
            const psk_client_hello =
                "160303012a01000126030300000000000000000000000000000000000000000000000000" ++
                "00000000000000000006130113021303010000f7002b0003020304000a00060004001d00" ++
                "17000d001400120403050306030804080508070904090509060032001c001a0401050106" ++
                "0104030503060308040805080608070904090509060033006b0069001d0020ad908a8a70" ++
                "8aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c67414e340017004104d797737d" ++
                "4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da9652224eaf39" ++
                "f459098b545d520900d372da6e73cf33c4032a8264e7bae4002d00020101002a00000029" ++
                "0031000c00062c035d829359262a6494002120aff93b723bc822305f0ff92e1db397712d" ++
                "7c054d17be8ca16f2057d7885c3ab2";
            const early_data =
                "17030300161ddb7d5df8924066b2536bf54b6e9804d51934bb1552";
        },
        .p256_approved => struct {
            const client_hello =
                "16030300c7010000c3030300000000000000000000000000000000000000000000000000" ++
                "000000000000000000041301130201000096002b0003020304000a000400020017000d00" ++
                "120010040305030603080408050904090509060032001c001a0401050106010403050306" ++
                "030804080508060807090409050906002d000201010033004700450017004104d797737d" ++
                "4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da9652224eaf39" ++
                "f459098b545d520900d372da6e73cf33c4032a8264e7bae4";
            const server_hello =
                "160303007b02000077030300000000000000000000000000000000000000000000" ++
                "0000000000000000000000130100004f0033004500170041042c2bad3ccb8d8925" ++
                "7282c1b82b0d4016f19c3f5d32c1f8907c943df795472e312dc827c92b69d03023" ++
                "0da8a212793e13209e48d5e6de1d218fd9cd2bae83dfed002b00020304";
            const server_flight =
                "17030302670cc2894e0ca25b66f87c79c4e9be6c58ba557f654c9e3a210b394f6612a947" ++
                "f849b588d628365c67884fe5e4bcbd41045dac5532f3582bfebc4bbb5b92f1f0fdc66505" ++
                "b46f8efeff49caed04e31c0636a38358f34a9a6347896ab81384b933a8883a6bd4f56474" ++
                "a92f9d511d13f9ca1d122567c345f79b39a92fbe9439ce27cbe36fd34887ee0c5a53ee16" ++
                "24793948950f9a525f4e9a1d9091a002a7629d2da53badbd7886cf8acbd6300a71ffbedc" ++
                "198389cb842a37e7804d2d05fd786eb14da707cdbf9b8e737acf9de085064d2e602d585a" ++
                "440a7b1df6240e40e9ff760c98440f5c5462a15c8ad1c9fdcddf66db5949888aeb6acec9" ++
                "f965d90dc8a62aeeaf8beb093c7a767f7f6b8ba1bb245ae9fd6d02acea3528312ee7f88a" ++
                "24ade1838c7f25a632a3ac5fbe4a65b2f5b08a6b7de02c9adf71d188462ec36c55b19f17" ++
                "2b87580c4cfa4778fd44907b04ab0a44c7537d0433a2f3b913880b122ee5f7b2cff59aff" ++
                "42e5482b966b347d14ea33a38fd81c8f4db8bad635920ea1520396f24c5b5fe16f3dd37c" ++
                "5277f3a2d38e9c57cc3533a81aefcaad00eb0b7ac9a7b6251d74b4fede81bcfd997ef48e" ++
                "83c3f5da5c1fa70baedb9925e6353933e373426f6b7d9a5820a8c75a6a24960f90faed6b" ++
                "5ae412a3d9f4a1c57bf7fd2d2f49f8a1e748c3a923cbe8edb3c09ee9c79412d20c5aaabb" ++
                "4a164a04b49b828d413a882a36c046c8a43649984cbf37245ee72f70526cf37ef2564e40" ++
                "dd928a51d0d22bceb01652d78977839a1d4ea31e6f82a9c4a290d1c1086dbdab93c332d6" ++
                "91857f0bbca72a29261ccf8b7360fd13ac2c604156c6e4ba72fa06d5f3382af610505153" ++
                "5ed9057154d9b6c2";
            const client_finished =
                "1703030035b68c568943ae0ed7482171bb4e204fae4fb9bc513f0dec7c7106f835a63633" ++
                "f49a70d8845585d8714bbea1b7ed7cc4e034ccd0f745";
            const server_close_notify =
                "17030300135e9be81b846ed7a3611228764eb2c2282a40b6";
            const client_close_notify =
                "1703030013dd9e1ac1986585c0adfb32ce2821e3d1db0d71";
            const psk_client_hello =
                "1603030100010000fc030300000000000000000000000000000000000000000000000000" ++
                "0000000000000000000413011302010000cf002b0003020304000a000400020017000d00" ++
                "120010040305030603080408050904090509060032001c001a0401050106010403050306" ++
                "0308040805080608070904090509060033004700450017004104d797737d4081542dfe11" ++
                "1a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da9652224eaf39f459098b545d" ++
                "520900d372da6e73cf33c4032a8264e7bae4002d00020101002a000000290031000c0006" ++
                "2c035d829359262a64940021207d2d1b5aa7da579a1b22331df2b6568b3f09ad7680537d" ++
                "e8b145e2e39a7568e2";
            const early_data =
                "1703030016daa285f77727bcb73861b344e1256bdb1221c5bcc44d";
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
