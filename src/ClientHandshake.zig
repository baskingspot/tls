//! TLS 1.3 client handshake state machine.
//!
//! Owns the running transcript hash and drives the handshake message sequence.
//! Does no I/O: the caller feeds in decrypted record bytes and receives bytes
//! to send. RFC 8446 §4, Appendix A.
const std = @import("std");
const assert = std.debug.assert;
const crypto = std.crypto;
const Sha256 = backend.sha2.Sha256;
const Sha384 = backend.sha2.Sha384;
const testing = std.testing;
const fuzz_compat = @import("fuzz_compat.zig");
const mem = std.mem;

const aead = @import("aead.zig");
const alert = @import("alert.zig");
const errors = @import("errors.zig");
const stdx = @import("stdx");
const buffer = stdx.buffer;
const certificate = @import("certificate.zig");
const Certificate = @import("certificate_parser.zig");
const certificate_request = @import("certificate_request.zig");
const client_hello = @import("client_hello.zig");
const capabilities = @import("capabilities.zig");
const backend = @import("crypto");
const encrypted_extensions = @import("encrypted_extensions.zig");
const extension_type = @import("extension_type.zig");
const OfferedExtensions = extension_type.OfferedExtensions;
const finished = @import("finished.zig");
const frame = @import("frame.zig");
pub const max_out_len = frame.max_wire_record_len;
pub const OutBuffer = frame.OutBuffer;
const handshake = @import("handshake.zig");
pub const HandshakeReader = handshake.Reader;
pub const HandshakeType = handshake.Type;
pub const KeyUpdateRequest = handshake.KeyUpdateRequest;
/// Max consecutive KeyUpdates with no intervening application data before we
/// treat the peer as flooding us. RFC 8446 §4.6.3 allows either side to force
/// updates, so the stream must be bounded. Reset by application data.
const max_post_handshake_key_updates = handshake.max_post_handshake_key_updates;
/// RFC 8446 §4.6.1 permits servers to send multiple NewSessionTickets. Keep a
/// separate, generous burst bound so tickets cannot consume the KeyUpdate cap.
const max_post_handshake_new_session_tickets =
    handshake.max_post_handshake_new_session_tickets;
const hkdf = @import("hkdf.zig");
const PskKind = hkdf.PskKind;
const handshake_key_pairs = @import("handshake_key_pairs.zig");
const hybrid_kex = @import("hybrid_kex.zig");
const traffic_secrets = @import("traffic_secrets.zig");
const memx = @import("memx.zig");
/// Named so a caller can spell the type its `Event.new_session_ticket` arm
/// carries. RFC 8446 §4.6.1.
pub const NewSessionTicket = @import("NewSessionTicket.zig");
const ec_kex = @import("ec_kex.zig");
const p256 = ec_kex.p256;
const p384 = ec_kex.p384;
const PendingWrite = @import("pending_write.zig").PendingWrite;
const RecordLayer = @import("RecordLayer.zig");
const root = @import("root.zig");
const CipherSuite = root.CipherSuite;
const AlpnError = root.AlpnError;
const AlpnProtocols = root.AlpnProtocols;
const Random = root.Random;
const server_hello = @import("server_hello.zig");
const SignatureScheme = @import("signature_scheme.zig").SignatureScheme;
const signature = @import("signature.zig");
pub const Signer = signature.Signer;
const certificate_chain = @import("certificate_chain.zig");
pub const CertificateChain = certificate_chain.CertificateChain;
const suite_state = @import("suite_state.zig");
const HashArm = suite_state.HashArm;
const transcript_util = @import("transcript.zig");
const wiremod = @import("wire.zig");
const x25519 = @import("x25519.zig");
const NamedGroup = @import("kex.zig").NamedGroup;

/// Caller-owned resumption ticket material derived from a NewSessionTicket.
/// The caller stores these and offers them later in a pre_shared_key
/// extension to resume a session. RFC 8446 §4.6.1, §4.2.11.
pub const SessionTicket = struct {
    /// Opaque ticket identity bytes (copied from the NewSessionTicket). The
    /// caller owns this storage; tls copies into the fixed-capacity buffer.
    identity: buffer.Array(u8, 256),
    /// PSK derived from the resumption_master_secret and the ticket nonce
    /// (HKDF-Expand-Label(resumption_master_secret, "resumption", nonce,
    /// Hash.length)). RFC 8446 §4.6.1, §7.4/§7.5. Capacity covers SHA-384.
    psk: buffer.Array(u8, 48),
    /// RFC 8446 §4.6.1 — ticket_age_add added to the client's view of ticket
    /// age to obfuscate it in the pre_shared_key extension.
    ticket_age_add: u32,
    /// RFC 8446 §4.6.1 — ticket lifetime in seconds.
    ticket_lifetime: u32,
    /// RFC 8446 §4.6.1, §4.2.10 — max_early_data_size from the early_data
    /// extension, if present (for 0-RTT policy; #3).
    max_early_data_size: ?u32,
    /// Cipher suite of the session that issued this ticket. The PSK binder is
    /// computed with this suite's hash (the hash under which the PSK was
    /// derived), so the offering client must use the same hash even before the
    /// new handshake negotiates a suite. RFC 8446 §4.2.11.2, §7.1.
    cipher_suite: CipherSuite,
    /// ALPN protocol selected in the session that issued this ticket. RFC 8446
    /// §4.2.10 binds 0-RTT acceptance to the ticket's ALPN: when the server
    /// accepts early_data, the negotiated ALPN must equal this value. Empty
    /// means the issuing session negotiated no ALPN (ALPN protocols are never
    /// empty, so empty is unambiguous).
    alpn_protocol: buffer.Array(u8, 255),

    /// A ticket with empty identity, PSK, and ALPN storage and the given
    /// resumption metadata.
    pub fn init(
        ticket_age_add: u32,
        ticket_lifetime: u32,
        cipher_suite: CipherSuite,
        max_early_data_size: ?u32,
    ) SessionTicket {
        return .{
            .identity = .empty,
            .psk = .empty,
            .ticket_age_add = ticket_age_add,
            .ticket_lifetime = ticket_lifetime,
            .max_early_data_size = max_early_data_size,
            .cipher_suite = cipher_suite,
            .alpn_protocol = .empty,
        };
    }

    /// Erase the ticket identity, PSK capacity, and metadata.
    /// The ticket is invalid after this call.
    pub fn secureZero(self: *SessionTicket) void {
        crypto.secureZero(u8, mem.asBytes(self));
    }
};

/// The ServerHello share for the group the first flight carried: X25519 by
/// default, P-256 in an approved-only build.
fn serverShareForTest(server_kp: x25519.KeyPair) server_hello.KeyShare {
    if (comptime root.capabilities.supportsGroup(.client, .x25519))
        return .{ .x25519 = server_kp.public_key };
    const seed: [32]u8 = @splat(0x5c);
    const p256_key = p256.KeyPair.generateDeterministic(.init(seed)) catch unreachable;
    return .{ .secp256r1 = p256_key.public_key };
}

/// A hand-built ClientHello whose first flight carries a group this build
/// advertises: X25519 by default, P-256 in an approved-only build, which does
/// not advertise X25519.
fn encodeClientHelloForTest(buf: []u8, key: x25519.PublicKey) ![]u8 {
    return client_hello.encode(buf, try clientHelloParamsForTest(key));
}

/// Params for `encodeClientHelloForTest`.
fn clientHelloParamsForTest(key: x25519.PublicKey) !client_hello.EncodeParams {
    if (comptime root.capabilities.supportsGroup(.client, .x25519))
        return .{ .random = .zero, .public_key = key };
    const seed: [32]u8 = @splat(0x5a);
    const p256_key = try p256.KeyPair.generateDeterministic(.init(seed));
    return .{
        .random = .zero,
        .public_key = key,
        .public_key_p256 = p256_key.public_key,
    };
}

/// These tests rewrite an X25519 first flight or hand-build the default
/// transcript, which an approved-only build does not produce. Their subject is
/// the default profile, so they do not apply there.
fn skipOutsideDefaultFirstFlight() error{SkipZigTest}!void {
    if (!root.capabilities.supportsGroup(.client, .x25519)) return error.SkipZigTest;
}

test "traffic secrets: retained only when requested" {
    var store: traffic_secrets.TrafficSecrets = .init();
    defer store.secureZero();

    var config = try testConfig(rfc8448_client_keypair);
    config.insecure_no_chain_anchor = true;

    var plain: ClientHandshake = .init(config);
    defer plain.deinit();
    try testing.expectError(error.NotRetained, plain.trafficSecrets());

    config.traffic_secrets = &store;
    var hs: ClientHandshake = .init(config);
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    const kept = try hs.trafficSecrets();
    try testing.expect(kept.client_handshake != null);
    try testing.expect(kept.server_handshake != null);
    try testing.expect(kept.client_application == null);
    try testing.expectEqual(@as(u8, 32), kept.len);
    try testing.expectEqual(@as(usize, 32), kept.client_handshake.?.bytes().len);
    // RFC 8448 §3 — server_handshake_traffic_secret for this trace.
    try testing.expectEqualSlices(
        u8,
        &[_]u8{
            0xb6, 0x7b, 0x7d, 0x69, 0x0c, 0xc1, 0x6c, 0x4e,
            0x75, 0xe5, 0x42, 0x13, 0xcb, 0x2d, 0x37, 0xb4,
            0xe9, 0xc9, 0x12, 0xbc, 0xde, 0xd9, 0x10, 0x5d,
            0x42, 0xbe, 0xfd, 0x59, 0xd3, 0x91, 0xad, 0x38,
        },
        kept.server_handshake.?.bytes(),
    );

    // The engine never wipes lent memory: the caller owns teardown of the store.
    const client_bytes = kept.client_handshake.?.bytes();
    hs.deinit();
    try testing.expect(store.client_handshake != null);
    try testing.expectEqualSlices(u8, client_bytes, store.client_handshake.?.bytes());
}

test "SessionTicket.secureZero erases identity, PSK, and metadata" {
    var ticket: SessionTicket = .init(0x11111111, 0x22222222, .aes_256_gcm_sha384, 0x33333333);
    ticket.identity.appendSliceAssumeCapacity(&(@as([256]u8, @splat(0xaa))));
    ticket.psk.appendSliceAssumeCapacity(&(@as([48]u8, @splat(0xbb))));
    ticket.secureZero();
    try testing.expect(mem.allEqual(u8, mem.asBytes(&ticket), 0));
}

const ClientHandshake = @This();

/// Upper bound on a leaf public key we retain across records. Covers RSA-4096
/// (~525-byte DER) with margin; ECDSA P-256/P-384 are far smaller.
const max_leaf_pub_key = 1024;
const LeafPublicKeyBuffer = buffer.Array(u8, max_leaf_pub_key);
const LegacySessionIdBuffer = buffer.Array(u8, 32);
const OfferedSuitesBuffer = buffer.Array(CipherSuite, 8);
// Upper bound on the number of signature schemes a peer may offer in a
// CertificateRequest / ClientHello. OpenSSL s_server offers ~16+ schemes in
// its CertificateRequest, so size generously above the backend's own
// certificate_verify_schemes set. RFC 8446 §4.2.3 has no hard cap; this is a
// defensive bound that maps overflow to HandshakeBufferTooShort rather than
// silent truncation (which would make a valid scheme look unoffered).
const OfferedSignatureSchemesBuffer = buffer.Array(SignatureScheme, 64);
const SelectedAlpnBuffer = buffer.Array(u8, 255);
const CertificateRequestContextBuffer = buffer.Array(u8, 255);
const HandshakeBuffer = buffer.Slice(u8);

/// Caller-owned client certificate chain and signer for client auth.
/// Mirrors ServerHandshake.ServerCredentials. RFC 8446 §4.4.2, §4.4.3.
const ClientCredentials = struct {
    chain: CertificateChain,
    signer: Signer,
};

/// Comfortable default for handshake-message reassembly across records, sized
/// to hold the server's Certificate chain plus margin. Unlike the server's
/// ClientHello bound this is a caller policy budget, not a protocol limit:
/// raise it for unusually large chains, lower it for memory-tight clients.
pub const recommended_handshake_storage = 4 * frame.max_plaintext_len;

/// Caller-owned backing for handshake-message reassembly. Declare one as
/// `.empty` and hand `&storage.buffer` to useHandshakeBuffer() (or pass it
/// via `Config.reassembly`).
pub const Storage = buffer.Array(u8, recommended_handshake_storage);

/// This type owns the client keypairs.
pub const KeyPairs = handshake_key_pairs.KeyPairs;

pub const HybridPolicyError = capabilities.HybridPolicyError;

pub const HybridPolicy = capabilities.HybridPolicy;

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Config = struct {
    pub const ValidationError = HybridPolicyError || error{MissingP384KeyPair};

    /// Ephemeral keypairs used for offered ClientHello key_share entries.
    /// X25519 and P-256 are present by default; P-384 is opt-in to avoid
    /// unconditional extra scalar generation and ClientHello bloat.
    keypairs: KeyPairs,
    /// This ASCII name controls SNI and verification. A DNS name is checked
    /// against DNS-ID SAN entries, and the caller supplies A-labels after IDNA
    /// conversion. An IPv4 or IPv6 literal is checked against iPAddress SAN
    /// entries instead (RFC 9525 §6.2.1) and is not sent as SNI, because
    /// RFC 6066 §3 forbids an address in HostName. null disables both SNI and
    /// hostname verification.
    /// Caller-owned: like alpn_protocols, the slice must outlive the
    /// handshake. (The C ABI copies the name into handle-owned storage; see
    /// baskingspot_tls_client_init_insecure in include/baskingspot_tls.h.)
    host_name: ?[]const u8,
    /// Current time in seconds since the Unix epoch for certificate validity.
    /// Required — callers that do not care must pass 0 explicitly.
    now_sec: i64,
    /// ClientHello random field (RFC 8446 §4.1.2). Stored and used by start().
    random: Random,
    /// Trust anchors for chain validation. null rejects the server Certificate
    /// unless `insecure_no_chain_anchor` is set.
    bundle: ?*const crypto.Certificate.Bundle = null,
    /// Test/demo opt-out from trust-anchor verification. Production clients
    /// should leave this false and provide `bundle`.
    insecure_no_chain_anchor: bool = false,
    /// ALPN protocols offered in ClientHello. Caller-owned; must live through
    /// ClientHello2 because HelloRetryRequest reuses them.
    alpn_protocols: AlpnProtocols = &.{},
    /// RFC 10024 hybrid-group policy. Disabled by default so existing caller
    /// buffer sizes and ClientHello shape remain unchanged.
    hybrid: HybridPolicy = .empty,
    /// Optional caller-owned storage for handshake-message reassembly. When
    /// non-null, the engine reassembles flight messages that span records.
    reassembly: ?[]u8 = null,
    /// Extensions appended to the ClientHello, verbatim. tls frames them and
    /// rejects a type it emits itself; the data is opaque. RFC 8446 §4.2.
    extra_extensions: []const extension_type.ExtraExtension = &.{},
    /// Extension types the server's EncryptedExtensions must carry. A missing
    /// one fails the handshake with `error.MissingRequiredExtension` and
    /// `missingExtension()` naming it.
    required_extensions: []const u16 = &.{},
    /// Caller storage for the extensions the server sent. Slices borrow the
    /// handshake message and are valid until the next record is processed.
    peer_extensions: ?*encrypted_extensions.ExtensionSink = null,
    /// Optional caller-owned storage for the TLS 1.3 traffic secrets. When
    /// non-null the engine keeps them for the connection's life and
    /// `trafficSecrets()` returns them; when null they are derived, used, and
    /// wiped exactly as before, and the accessor returns `error.NotRetained`.
    /// Retention is opt-in because it lengthens the window in which keying
    /// material sits in memory. RFC 8446 §7.1.
    traffic_secrets: ?*traffic_secrets.TrafficSecrets = null,

    /// Validate local hybrid policy before handshake construction or wire I/O.
    pub fn validate(self: *const Config) ValidationError!void {
        try validateHybridPolicy(self.hybrid, &self.keypairs);
    }
};

pub const ConfigError = Config.ValidationError;

test "HybridPolicy.validate rejects an initial share outside its group list" {
    const policy: HybridPolicy = .{
        .supported_groups = &.{.x25519_mlkem768},
        .initial_key_share = .secp256r1_mlkem768,
    };
    try testing.expectError(error.InvalidHybridPolicy, policy.validate());
}

test "Config.validate reports unavailable groups and missing P-384 material" {
    var keypairs: KeyPairs = try .init(.generate());
    defer keypairs.secureZero();
    const config: Config = .{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{
            .supported_groups = &.{.secp384r1_mlkem1024},
            .initial_key_share = null,
        },
    };
    if (capabilities.supportsHybridGroup(.client, .secp384r1_mlkem1024)) {
        try testing.expectError(error.MissingP384KeyPair, config.validate());
    } else {
        try testing.expectError(error.HybridGroupUnavailable, config.validate());
    }
}

test "start validates hybrid policy before key generation and output" {
    var keypairs: KeyPairs = try .init(.generate());
    defer keypairs.secureZero();
    var client: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{
            .supported_groups = &.{.x25519_mlkem768},
            .initial_key_share = .secp256r1_mlkem768,
        },
    });
    defer client.deinit();

    var out: [max_out_len]u8 = @splat(0xaa);
    try testing.expectError(error.InvalidHybridPolicy, client.start(&out));
    try testing.expect(client.kem_key == null);
    try testing.expect(mem.allEqual(u8, &out, 0xaa));
}

// RFC 8446 §4.2.8 — every KeyShareEntry carries the sender's real public
// key. A deferred server-side key is all zero, so init refuses it (#136).
test "init refuses deferred X25519 or P-256 keypairs" {
    var deferred = [_]KeyPairs{
        try .init(.generate()),
        .initDeferredP256(.generate(), .init(@splat(0x42))),
        .initDeferred(.init(@splat(0x11)), .init(@splat(0x42))),
    };
    // No constructor defers X25519 alone; the check must not depend on one.
    deferred[0].derived.remove(.x25519);
    for (&deferred) |*kp| {
        defer kp.secureZero();
        try testing.expectError(error.DeferredKeyPair, requireDerivedKeyPairs(kp));
    }
    var eager: KeyPairs = try .init(.generate());
    defer eager.secureZero();
    try requireDerivedKeyPairs(&eager);
}

const ServerFlightProgress = enum {
    none,
    certificate_verified,
    certificate_verify_verified,
    finished_verified,
};

/// The handshake-traffic RecordLayers derived once the key exchange completes.
/// `rx` decrypts the server's flight (server handshake traffic secret);
/// `tx` encrypts our Finished (client handshake traffic secret).
const HandshakeKeys = struct {
    rx: RecordLayer,
    tx: RecordLayer,

    /// Application-traffic RecordLayers plus the encoded client Finished
    /// plaintext (a slice into the caller's buffer).
    const WithFinished = struct {
        finished: []const u8,
        rx: RecordLayer,
        tx: RecordLayer,
    };
};

/// RFC 8446 Appendix A.1 — client state machine, trimmed to the flows we
/// support (full 1-RTT handshake, no PSK, no client credentials). HRR is
/// handled inline in wait_sh without a separate state.
pub const State = enum {
    start,
    wait_sh,
    wait_ee,
    wait_cert_or_cr,
    wait_cert,
    wait_cv,
    wait_finished,
    /// Server flight verified; client must send its Finished next.
    send_finished,
    connected,
};

// The suite type is shared with the server: one definition of the transcript
// and key schedule, in `suite_state.zig`. Client-only operations are free
// functions over it below.
const Suite = suite_state.Suite;

/// RFC 8446 §4.4.3 — verify the CertificateVerify signature against the
/// leaf public key (extracted earlier from the Certificate message) and the
/// transcript through Certificate (snapshotted here, before CV is
/// absorbed). The digest stays inside the arm.
fn verifyCertificate(
    suite: *const Suite,
    cv_msg: []const u8,
    pub_key: []const u8,
    offered_schemes: []const SignatureScheme,
) certificate.VerifyError!void {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| {
            const th = s.transcript.peek();
            try certificate.verifyCertificateVerify(
                .server,
                cv_msg,
                pub_key,
                &th,
                offered_schemes,
            );
        },
    }
}

/// RFC 8446 §4.4.4 — verify the server's Finished MAC. Snapshots the
/// transcript through CertificateVerify (the state before Finished is
/// absorbed) and checks the MAC with the retained server finished key.
fn verifyServerFinished(
    suite: *const Suite,
    finished_msg: []const u8,
) finished.VerifyError!void {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| {
            const th = s.transcript.peek();
            try finished.verify(
                @TypeOf(s.transcript),
                finished_msg,
                &s.server_finished_key.data,
                &th,
            );
        },
    }
}

fn writeTranscriptHash(suite: *const Suite, out: *[48]u8) u8 {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| {
            const th = s.transcript.peek();
            @memcpy(out[0..th.len], th[0..]);
            return th.len;
        },
    }
}

/// RFC 8446 §4.4.4, §7.1 — encode the client Finished and derive the
/// application-traffic RecordLayers. Client authentication splits the two
/// transcript contexts: Finished covers any client Certificate/Verify,
/// while application secrets are still derived through the server Finished.
/// The plaintext Finished is written to `out`; rx/tx are application-keyed.
fn finishHandshake(
    suite: *Suite,
    out: []u8,
    app_transcript_hash: []const u8,
    capture: ?*traffic_secrets.TrafficSecrets,
) (error{BufferTooShort} || aead.Error)!HandshakeKeys.WithFinished {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| {
            const H = @TypeOf(s.*).Hkdf;
            const th = s.transcript.peek();
            const fin = try finished.encode(
                @TypeOf(s.transcript),
                out,
                &s.client_finished_key.data,
                &th,
            );

            assert(app_transcript_hash.len == H.prk_len);
            var app_th: H.TranscriptHash = undefined;
            @memcpy(app_th.data[0..], app_transcript_hash);

            var master = H.masterSecret(s.handshake_secret);
            defer master.secureZero();
            var master_key: H.Keyed = .init(&master.data);
            defer master_key.secureZero();
            s.client_app_secret = H.deriveSecretKeyed(&master_key, "c ap traffic", &app_th);
            s.server_app_secret = H.deriveSecretKeyed(&master_key, "s ap traffic", &app_th);
            if (capture) |keep| {
                keep.setClientApplication(s.client_app_secret.data[0..H.prk_len]);
                keep.setServerApplication(s.server_app_secret.data[0..H.prk_len]);
            }

            s.transcript.update(fin); // client Finished now part of the transcript

            // RFC 8446 §7.5 — resumption_master_secret over the transcript
            // through the client Finished. Derived before
            // forgetHandshakeSecrets wipes the handshake_secret (which feeds
            // the master secret).
            const res_th: H.TranscriptHash = .init(s.transcript.peek());
            s.resumption_master = H.deriveSecretKeyed(&master_key, "res master", &res_th);
            s.resumption_master_valid = true;

            var tx = try H.makeRecordLayer(s.aead, s.client_app_secret);
            errdefer tx.deinit();
            const rx = try H.makeRecordLayer(s.aead, s.server_app_secret);
            s.forgetHandshakeSecrets();

            return .{
                .finished = fin,
                .tx = tx,
                .rx = rx,
            };
        },
    }
}

/// RFC 8446 §7.2 — ratchet our sending (client) application key and return
/// the fresh RecordLayer (sequence number reset to 0).
pub fn ratchetClientKey(self: *Suite) aead.Error!RecordLayer {
    switch (self.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| return s.ratchetClientKey(),
    }
}

/// RFC 8446 §7.2 — ratchet the peer's sending (server) application key and
/// return the fresh RecordLayer (sequence number reset to 0).
pub fn ratchetServerKey(self: *Suite) aead.Error!RecordLayer {
    switch (self.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| return s.ratchetServerKey(),
    }
}

/// RFC 8446 §7.1 — mix the DHE shared secret into the key schedule and
/// derive the handshake-traffic keys. Call once, after the transcript has
/// absorbed ClientHello and ServerHello.
///
/// Snapshots the transcript at the ServerHello point and derives every
/// secret rooted there — traffic keys and both finished keys — because the
/// running hash moves on and cannot be rewound. The handshake secret and
/// finished keys are retained in the arm; the RecordLayers are returned.
fn deriveHandshakeKeys(
    suite: *Suite,
    dhe: []const u8,
    psk: ?[]const u8,
    capture: ?*traffic_secrets.TrafficSecrets,
) aead.Error!HandshakeKeys {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| {
            const H = @TypeOf(s.*).Hkdf;
            s.handshake_secret = H.handshakeSecretFor(psk, dhe);

            const th: H.TranscriptHash = .init(s.transcript.peek());
            var handshake_key: H.Keyed = .init(&s.handshake_secret.data);
            defer handshake_key.secureZero();
            var client_secret = H.deriveSecretKeyed(&handshake_key, "c hs traffic", &th);
            defer client_secret.secureZero();
            var server_secret = H.deriveSecretKeyed(&handshake_key, "s hs traffic", &th);
            defer server_secret.secureZero();
            if (capture) |keep| keep.setHandshake(
                client_secret.data[0..H.prk_len],
                server_secret.data[0..H.prk_len],
            );

            var rx = try H.makeRecordLayerAndFinishedKey(
                s.aead,
                server_secret,
                &s.server_finished_key,
            );
            errdefer rx.deinit();
            const tx = try H.makeRecordLayerAndFinishedKey(
                s.aead,
                client_secret,
                &s.client_finished_key,
            );

            return .{ .rx = rx, .tx = tx };
        },
    }
}

state: State,
suite: Suite,
/// Ephemeral keypairs for the offered key shares.
keypairs: KeyPairs,
/// ClientHello random (RFC 8446 §4.1.2), stored from Config for start().
random: Random,
/// Handshake-traffic RecordLayers, installed by processServerHello.
rx: RecordLayer,
tx: RecordLayer,
/// Set when a method hands the caller bytes that MUST be written to the
/// transport (Finished, KeyUpdate response, application data). Blocks further
/// engine calls until completeWrite() acknowledges the write — so a dropped
/// write can't silently desync the connection.
pending_write: PendingWrite,
/// Certificate validation policy, applied during the server flight. Set a trust
/// bundle or the explicit insecure_no_chain_anchor test/demo opt-in before
/// processing the server Certificate.
policy: certificate.Policy,
/// Leaf public key extracted from the Certificate message, copied here so it
/// survives until CertificateVerify (which may arrive in a later record —
/// openssl sends each flight message in its own record). Sized for RSA-4096.
leaf_pub_key: LeafPublicKeyBuffer,
/// Optional caller-owned storage for a handshake message that spans encrypted
/// records. Empty means spanning messages are rejected with UnexpectedEof.
handshake_buf: HandshakeBuffer,
/// Caller-owned storage retaining the verified server Certificate message.
/// Empty disables peer-chain introspection.
peer_certificate: HandshakeBuffer,
/// DER views into `peer_certificate`, leaf first.
peer_chain: buffer.Array([]const u8, 8),
/// Consecutive KeyUpdates seen with no intervening application data.
post_handshake_key_update_count: u8,
/// Consecutive NewSessionTickets seen with no intervening application data.
post_handshake_new_session_ticket_count: u8,
/// An inbound KeyUpdate request must be answered before kTLS handoff.
key_update_obligation: handshake.KeyUpdateObligation,
/// Most recent non-close_notify peer alert (RFC 8446 §6.2); close_notify (§6.1)
/// never sets it.
last_peer_alert: ?alert.Alert,
/// Ordered verification progress through the server flight. Finished emission
/// requires Certificate, CertificateVerify, and Finished to verify in sequence.
server_flight_progress: ServerFlightProgress,
/// ClientHello legacy_session_id expected back in ServerHello.
legacy_session_id: LegacySessionIdBuffer,
/// Recognized cipher suites offered in ClientHello.
offered_suites: OfferedSuitesBuffer,
/// Recognized signature schemes offered in ClientHello.signature_algorithms.
offered_signature_schemes: OfferedSignatureSchemesBuffer,
/// Effective certificate signature schemes offered in ClientHello:
/// `signature_algorithms_cert` when present, else `signature_algorithms`.
offered_cert_signature_schemes: signature.OfferedCertificateSchemes,
/// Offered ClientHello extensions tracked for validating server responses.
offered_extensions: OfferedExtensions,
offered_groups: client_hello.SupportedGroups,
/// Groups that had KeyShareEntry values in ClientHello1. HRR selected_group
/// must not be one of these groups. RFC 8446 §4.2.8.
offered_key_shares: client_hello.SupportedGroups,
/// ALPN protocols offered in ClientHello. Caller-owned, must live until start().
alpn_protocols: AlpnProtocols,
selected_alpn: SelectedAlpnBuffer,
/// CertificateRequest context echoed in the client Certificate when the server
/// asks for client authentication. Empty context is valid, so the bool carries
/// presence separately.
certificate_request_context: CertificateRequestContextBuffer,
/// Signature schemes the server offered in CertificateRequest, captured so
/// the client CertificateVerify scheme can be checked against them at
/// clientFinished time (RFC 8446 §4.4.3: the scheme MUST be one the server
/// offered). Slices into the record buffer would not survive across records.
offered_cr_signature_schemes: OfferedSignatureSchemesBuffer,
received_certificate_request: bool,
/// Caller-owned client certificate chain + signer for client authentication.
/// null sends an empty Certificate when the server sends CertificateRequest
/// (existing behavior). When set, the client emits a real Certificate chain
/// and a CertificateVerify signed with the client private key before Finished.
/// RFC 8446 §4.4.2, §4.4.3. Caller-owned: tls stores references and does not
/// copy; the chain and signer must outlive the handshake.
client_credentials: ?ClientCredentials,
/// PSK offered through startWithPsk or startWithExternalPsk (RFC 8446
/// §4.2.11), retained so processServerHello can use it as the early secret
/// when the server selects it. The caller's PSK and identity bytes must
/// outlive the handshake.
offered_psk: ?[]const u8,
offered_psk_identity: ?[]const u8,
/// Exact value encoded in ClientHello1 and retained for a possible retry.
offered_psk_obfuscated_ticket_age: u32,
offered_psk_cipher_suite: CipherSuite,
/// Binder label provisioned with the PSK. RFC 8446 §7.1.
offered_psk_kind: PskKind,
/// ALPN protocol of the session that issued a resumption ticket (RFC 8446
/// §4.2.10). Empty for an external PSK or a session that negotiated no ALPN.
offered_psk_alpn: []const u8,
/// Whether the server selected our offered PSK (RFC 8446 §4.2.11). Set in
/// processServerHello from ServerHello `pre_shared_key.selected_identity`.
/// The PSK fast-path (bare Finished after EncryptedExtensions, no
/// Certificate/CertificateVerify) is only legal when the server actually
/// selected the PSK — gating on `offered_psk` alone is an authentication
/// bypass, since a client that offered a ticket but the server declined it
/// gets pure-DHE keys and must receive a full authenticated flight.
server_selected_psk: bool,
/// Early traffic (0-RTT) RecordLayer for sending data before the server
/// Finished, derived from the PSK early secret + the ClientHello transcript.
/// null when 0-RTT is not offered. RFC 8446 §4.2.10, §7.1.
early_tx: ?RecordLayer,
/// RFC 8446 §4.2.10, §4.5 — set from the EncryptedExtensions early_data
/// extension. When true, the client MUST send EndOfEarlyData (under the
/// early traffic key) after the server Finished and before its own Finished.
/// When false (server declined), the client MUST NOT send EndOfEarlyData and
/// clears early_tx.
server_accepted_early_data: bool,
/// RFC 10024 hybrid-group policy copied from Config.
hybrid: HybridPolicy,
/// Pure ML-KEM backend handle plus the selected RFC 10024 hybrid group. The
/// ECDHE scalar remains in keypairs; tls owns the component ordering.
kem_key: ?hybrid_kex.ClientKeyPair,
/// The cipher suite field is needed to pick the right HKDF hash for the early
/// secret; it must match the negotiated suite for resumption.
/// Transcript hash through the server Finished. Client-auth messages are sent
/// after that point, but application traffic secrets are still derived here.
server_finished_hash: [48]u8,
server_finished_hash_len: u8,
/// The named group selected by HelloRetryRequest, or null if no HRR was
/// received. Set during HRR processing; the real ServerHello must use the
/// same group. RFC 8446 §4.1.4.
retry_selected_group: ?NamedGroup,
/// Caller storage for retained traffic secrets, or null when not requested.
traffic_secret_storage: ?*traffic_secrets.TrafficSecrets,
/// Extensions this client offers and requires, plus where the server's land.
extra_extensions: []const extension_type.ExtraExtension,
required_extensions: []const u16,
peer_extensions: ?*encrypted_extensions.ExtensionSink,
/// The required extension the server omitted, or 0. Set before
/// `error.MissingRequiredExtension` is returned.
missing_extension: u16,

/// A client sends its shares in the first flight: nothing to defer. A
/// deferred key would go out as an all-zero X25519 or P-256 share.
fn requireDerivedKeyPairs(keypairs: *const KeyPairs) error{DeferredKeyPair}!void {
    if (!keypairs.derived.eql(.full)) return error.DeferredKeyPair;
}

/// Start a client handshake from a Config. The Config's `host_name` is the
/// single source for SNI and certificate validation; `now_sec` is required.
/// `policy` remains public for advanced overrides (e.g. leaf_usage) after init.
pub fn init(config: Config) ClientHandshake {
    // The check must survive ReleaseFast: a caller bug, not a runtime
    // condition.
    requireDerivedKeyPairs(&config.keypairs) catch
        @panic("ClientHandshake.init: deferred keypair (server-only constructor)");
    var policy: certificate.Policy = .init;
    policy.bundle = config.bundle;
    policy.insecure_no_chain_anchor = config.insecure_no_chain_anchor;
    policy.now_sec = config.now_sec;
    policy.host_name = config.host_name;
    return .{
        .state = .start,
        // Hash unknown until ServerHello: run both candidate transcripts.
        .suite = .init(),
        .keypairs = config.keypairs,
        .random = config.random,
        .rx = undefined,
        .tx = undefined,
        .pending_write = .idle,
        .policy = policy,
        .leaf_pub_key = .empty,
        .handshake_buf = if (config.reassembly) |buf| .init(buf) else .empty,
        .peer_certificate = .empty,
        .peer_chain = .empty,
        .post_handshake_key_update_count = 0,
        .post_handshake_new_session_ticket_count = 0,
        .key_update_obligation = .none,
        .last_peer_alert = null,
        .server_flight_progress = .none,
        .legacy_session_id = .empty,
        .offered_suites = .empty,
        .offered_signature_schemes = .empty,
        .offered_cert_signature_schemes = .empty,
        .offered_extensions = .empty,
        .offered_groups = .empty,
        .offered_key_shares = .empty,
        .alpn_protocols = config.alpn_protocols,
        .selected_alpn = .empty,
        .certificate_request_context = .empty,
        .offered_cr_signature_schemes = .empty,
        .received_certificate_request = false,
        .client_credentials = null,
        .offered_psk = null,
        .offered_psk_identity = null,
        .offered_psk_obfuscated_ticket_age = 0,
        .offered_psk_cipher_suite = .aes_128_gcm_sha256,
        .offered_psk_kind = .resumption,
        .offered_psk_alpn = "",
        .server_selected_psk = false,
        .early_tx = null,
        .server_accepted_early_data = false,
        .hybrid = config.hybrid,
        .kem_key = null,
        .server_finished_hash = @splat(0),
        .server_finished_hash_len = 0,
        .retry_selected_group = null,
        .traffic_secret_storage = config.traffic_secrets,
        .extra_extensions = config.extra_extensions,
        .required_extensions = config.required_extensions,
        .peer_extensions = config.peer_extensions,
        .missing_extension = 0,
    };
}

fn validateHybridPolicy(policy: HybridPolicy, keypairs: *const KeyPairs) ConfigError!void {
    try policy.validate();
    if (policy.requiresP384() and keypairs.p384 == null)
        return error.MissingP384KeyPair;
}

/// Release backend handles and zero every secret this engine owns inline.
///
/// Does NOT touch caller-owned storage. The reassembly buffer from
/// `useHandshakeBuffer`, the retention buffer from `usePeerCertificateBuffer`,
/// and the `RecordBuffer` storage are lent to the engine, so zeroing them is
/// the caller's call at the point they are declared. `self.* = undefined` is
/// not a wipe either: it is a no-op in ReleaseFast, which is why the secrets
/// below are cleared explicitly with volatile stores. See #81.
pub fn deinit(self: *ClientHandshake) void {
    switch (self.state) {
        .wait_ee,
        .wait_cert_or_cr,
        .wait_cert,
        .wait_cv,
        .wait_finished,
        .send_finished,
        .connected,
        => {
            self.rx.deinit();
            self.tx.deinit();
        },
        .start, .wait_sh => {},
    }
    // Early traffic keys precede ServerHello and survive an aborted wait_sh.
    if (self.early_tx) |*early_tx| early_tx.deinit();
    if (self.kem_key) |*key| key.deinit();
    self.suite.secureZero();
    self.keypairs.secureZero();
    self.* = undefined;
}

/// Acknowledge that the bytes from the last engine call were written to the
/// transport, clearing the pending-write block. Call after writing any
/// `.write` event or send-method result.
pub fn completeWrite(self: *ClientHandshake) void {
    self.pending_write.clear();
}

/// Most recent non-close_notify peer alert (RFC 8446 §6.2), or null if none.
/// A later peer alert replaces an earlier one; close_notify (§6.1) and
/// malformed records leave it unchanged. If another task owns RX through
/// `receiveRecord`, read this only after that task joins.
pub fn lastPeerAlert(self: *const ClientHandshake) ?alert.Alert {
    return self.last_peer_alert;
}

pub const StartError = error{
    BufferTooShort,
    InvalidServerName,
    ServerNameTooLong,
    IdentityTooLong,
    EmptyIdentity,
    PskTooShort,
    InvalidBinderLength,
    ClientHelloTooLarge,
} || AlpnError || aead.Error || hybrid_kex.Error || ConfigError ||
    extension_type.ExtraExtensionError;

/// Provide caller-owned storage for reassembling handshake messages that span
/// encrypted records (large certificate chains, fragmented flights). Without
/// this, a spanning message is rejected with UnexpectedEof. The storage must
/// live at least until the handshake completes.
///
/// The caller owns clearing it. Reassembled handshake plaintext stays in this
/// buffer after `deinit`, which never writes to memory it was lent; zero it
/// where it is declared if that matters to you. See #81.
pub fn useHandshakeBuffer(self: *ClientHandshake, storage: []u8) void {
    assert(self.handshake_buf.len == 0);
    self.handshake_buf = .init(storage);
}

/// Retain the verified server certificate chain for connection introspection.
/// The caller owns `storage`, which must outlive the handshake and any returned
/// peer-certificate slices.
///
/// The caller also owns clearing it. The retained DER stays in this buffer
/// after `deinit`, which never writes to memory it was lent. Certificates are
/// public data, so this is hygiene rather than disclosure — but do not read
/// `deinit` as having handled it. See #81.
/// Provide caller-owned storage for the traffic secrets. Equivalent to setting
/// `Config.traffic_secrets` at construction. The caller owns clearing it: the
/// engine writes the secrets there and never wipes lent memory on teardown.
pub fn useTrafficSecretStorage(
    self: *ClientHandshake,
    storage: *traffic_secrets.TrafficSecrets,
) void {
    assert(self.state == .start);
    storage.* = .init();
    self.traffic_secret_storage = storage;
}

/// The retained traffic secrets, or `error.NotRetained` when the caller did not
/// ask for them. Never returns zeros: an absent request is an error, not an
/// empty answer. Fields are null until the handshake derives them.
pub fn trafficSecrets(
    self: *const ClientHandshake,
) error{NotRetained}!*const traffic_secrets.TrafficSecrets {
    return self.traffic_secret_storage orelse error.NotRetained;
}

/// The required extension the server omitted, or 0. Meaningful only after
/// `error.MissingRequiredExtension`.
pub fn missingExtension(self: *const ClientHandshake) u16 {
    return self.missing_extension;
}

pub fn usePeerCertificateBuffer(self: *ClientHandshake, storage: []u8) void {
    assert(self.state == .start);
    assert(self.peer_certificate.buffer.len == 0);
    self.peer_certificate = .init(storage);
}

/// Return the verified server certificate chain, leaf first. The DER slices
/// are valid until deinit. Empty means no retention buffer was configured.
pub fn peerCertificateChain(self: *const ClientHandshake) []const []const u8 {
    if (self.state != .connected) return &.{};
    return self.peer_chain.constSlice();
}

/// Offer ALPN protocols in ClientHello. Each protocol must be 1..255 bytes.
/// The slice is caller-owned and only needs to live until start() encodes it.
pub fn offerAlpn(self: *ClientHandshake, protocols: AlpnProtocols) void {
    assert(self.state == .start);
    self.alpn_protocols = protocols;
}

/// The ALPN protocol selected by the server, if any. Stable after the
/// EncryptedExtensions message is processed.
pub fn selectedAlpnProtocol(self: *const ClientHandshake) ?[]const u8 {
    if (self.selected_alpn.len == 0) return null;
    return self.selected_alpn.constSlice();
}

/// Return the cipher suite selected in ServerHello. Valid after ServerHello.
pub fn cipherSuite(self: *const ClientHandshake) CipherSuite {
    assert(self.state != .start);
    assert(self.state != .wait_sh);
    return switch (self.suite) {
        .buffering => unreachable,
        .sha256 => |s| s.aead,
        .sha384 => |s| s.aead,
    };
}

/// Store caller-owned client certificate credentials for client authentication.
/// `certs_der` is a list of DER certificates (leaf first) and `signer` signs
/// the client CertificateVerify. Both must outlive the handshake; tls stores
/// references and does not copy. Call before start(). RFC 8446 §4.4.2, §4.4.3.
pub fn setCredentials(self: *ClientHandshake, certs_der: []const []const u8, signer: Signer) void {
    self.setCertificateChain(.init(certs_der), signer);
}

/// Store a caller-owned certificate chain + signer for client auth. See
/// setCredentials for lifetime requirements.
pub fn setCertificateChain(self: *ClientHandshake, chain: CertificateChain, signer: Signer) void {
    assert(self.state == .start);
    self.client_credentials = .{ .chain = chain, .signer = signer };
}

/// The `server_name` value to put in a ClientHello, or null for none.
///
/// `host_name` is also the certificate reference identity, and an address
/// literal is a legitimate one (RFC 9525 §6.2.1). It is not a legitimate
/// HostName, though: RFC 6066 §3 forbids a literal IPv4 or IPv6 address in the
/// server_name extension. So an address-literal host verifies against
/// `iPAddress` SANs and sends no SNI, which is what every other TLS stack does.
fn sniName(self: *const ClientHandshake) ?[]const u8 {
    const host_name = self.policy.host_name orelse return null;
    if (Certificate.Parsed.isAddressLiteral(host_name)) return null;
    return host_name;
}

/// ClientHello params for this handshake's first flight, given the RFC 10024
/// share the caller resolved. Both the plain and the PSK encoder read it, so
/// the two flights cannot drift apart.
fn clientHelloParams(
    self: *const ClientHandshake,
    hybrid_share: ?client_hello.KemShare,
) client_hello.EncodeParams {
    return .{
        .random = self.random,
        .public_key = self.keypairs.x25519.public_key,
        .public_key_p256 = self.keypairs.p256.public_key,
        .public_key_p384 = if (self.keypairs.p384) |keypair| keypair.public_key else null,
        .server_name = self.sniName(),
        .alpn_protocols = self.alpn_protocols,
        .hybrid_groups = self.hybrid.supported_groups,
        .hybrid_share = hybrid_share,
        .extra_extensions = self.extra_extensions,
    };
}

/// Begin the handshake: encode a ClientHello using the Config's `host_name`
/// (for SNI) and `random`, frame it as a plaintext record into `out`, absorb
/// it into the transcript, and advance start -> wait_sh. Returns the wire-ready
/// record to send (then completeWrite() once sent). RFC 8446 §4.1.2, §5.1.
pub fn start(self: *ClientHandshake, out: []u8) StartError![]const u8 {
    assert(self.state == .start);
    if (out.len < frame.header_len) return error.BufferTooShort;

    // RFC 10024 §4.1 — a requested hybrid share either succeeds or start()
    // reports the provider/configuration error. Never silently emit a
    // classical-only ClientHello after explicit PQ intent.
    try validateHybridPolicy(self.hybrid, &self.keypairs);
    var hybrid_public: [hybrid_kex.max_client_share_len]u8 = undefined;
    var hybrid_share: ?client_hello.KemShare = null;
    if (self.hybrid.initial_key_share) |group| {
        if (self.kem_key == null)
            self.kem_key = try .generate(group);
        const public_key = try self.kem_key.?.publicKey(&self.keypairs, &hybrid_public);
        hybrid_share = .{ .group = group, .data = public_key };
    }

    const ch = try client_hello.encode(
        out[frame.header_len..],
        self.clientHelloParams(hybrid_share),
    );
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(out[0..frame.header_len]);
    self.injectClientHello(ch);
    self.pending_write.mark();
    return out[0 .. frame.header_len + ch.len];
}

/// Begin a PSK resumption handshake: encode a ClientHello offering `ticket` in
/// a pre_shared_key extension (the last extension, RFC 8446 §4.2.11) with a
/// psk_dhe_ke key exchange mode, compute the PSK binder over the truncated
/// ClientHello prefix (§4.2.11.2), and patch it in. The full ClientHello is
/// absorbed into the transcript. `out` receives the wire-ready record. RFC
/// 8446 §4.1.3, §4.2.11.
pub fn startWithPsk(
    self: *ClientHandshake,
    ticket: *const SessionTicket,
    out: []u8,
    offer_early_data: bool,
) StartError![]const u8 {
    const offer = offer_early_data and ticket.max_early_data_size != null;
    return self.startWithPskOffer(
        ticket.identity.constSlice(),
        ticket.psk.constSlice(),
        ticket.cipher_suite,
        .resumption,
        ticket.ticket_age_add,
        ticket.alpn_protocol.constSlice(),
        offer,
        out,
    );
}

/// Begin a handshake with an externally provisioned PSK. The ClientHello
/// offers `identity` with an obfuscated ticket age of zero and only the
/// psk_dhe_ke key exchange mode. External PSKs do not offer early data through
/// this entry point. Call offerAlpn() first to offer ALPN protocols. The
/// identity must be non-empty, and the PSK must contain at least 16 bytes
/// (RFC 9257 §6). Both slices must outlive the handshake. RFC 8446 §2.2,
/// §4.2.9, §4.2.11.1.
pub fn startWithExternalPsk(
    self: *ClientHandshake,
    identity: []const u8,
    psk: []const u8,
    suite: CipherSuite,
    out: []u8,
) StartError![]const u8 {
    if (identity.len == 0) return error.EmptyIdentity;
    // RFC 9257 §6 requires at least 128 bits for an external PSK.
    if (psk.len < 16) return error.PskTooShort;
    return self.startWithPskOffer(identity, psk, suite, .external, 0, "", false, out);
}

fn startWithPskOffer(
    self: *ClientHandshake,
    identity: []const u8,
    psk: []const u8,
    suite: CipherSuite,
    psk_kind: PskKind,
    obfuscated_ticket_age: u32,
    ticket_alpn: []const u8,
    offer_early_data: bool,
    out: []u8,
) StartError![]const u8 {
    assert(self.state == .start);
    if (out.len < frame.header_len) return error.BufferTooShort;
    // The binder hash length is the hash length provisioned with the PSK.
    const binder_len: u8 = switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => 32,
        .aes_256_gcm_sha384 => 48,
    };

    // PSK authentication retains the full RFC 10024 policy: psk_dhe_ke still
    // negotiates a fresh (possibly hybrid) shared secret. Explicit hybrid
    // intent fails closed just as start() does.
    try validateHybridPolicy(self.hybrid, &self.keypairs);
    var hybrid_public: [hybrid_kex.max_client_share_len]u8 = undefined;
    var hybrid_share: ?client_hello.KemShare = null;
    if (self.hybrid.initial_key_share) |group| {
        if (self.kem_key == null)
            self.kem_key = try .generate(group);
        const public_key = try self.kem_key.?.publicKey(&self.keypairs, &hybrid_public);
        hybrid_share = .{ .group = group, .data = public_key };
    }

    const r = try client_hello.encodeWithPsk(
        out[frame.header_len..],
        self.clientHelloParams(hybrid_share),
        .{
            .mode = .psk_dhe_ke,
            .identity = identity,
            .obfuscated_ticket_age = obfuscated_ticket_age,
            .binder_len = binder_len,
            .early_data = if (offer_early_data) .offer else .none,
        },
    );
    const ch = r.msg;
    if (ch.len > frame.max_plaintext_len) return error.ClientHelloTooLarge;

    // Compute the binder over the truncated prefix. RFC 8446 §4.2.11.2:
    // binder = HMAC(finished_key, Hash(prefix)), where the binder key chain is
    // pskEarlySecret(psk) -> binderKey(psk_kind) -> finishedKey.
    switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
            const H = hkdf.HkdfSha256;
            var early = H.pskEarlySecret(psk);
            defer early.secureZero();
            var binder_key = H.binderKey(early, psk_kind);
            defer binder_key.secureZero();
            var fin_key = H.finishedKey(.{ .data = binder_key.data });
            defer fin_key.secureZero();
            var th: H.TranscriptHash = undefined;
            Sha256.hash(ch[0..r.prefix_len], &th.data, .{});
            const binder = H.binder(fin_key, &th);
            @memcpy(ch[r.binder_offset..][0..binder_len], &binder);
        },
        .aes_256_gcm_sha384 => {
            const H = hkdf.HkdfSha384;
            var early = H.pskEarlySecret(psk);
            defer early.secureZero();
            var binder_key = H.binderKey(early, psk_kind);
            defer binder_key.secureZero();
            var fin_key = H.finishedKey(.{ .data = binder_key.data });
            defer fin_key.secureZero();
            var th: H.TranscriptHash = undefined;
            Sha384.hash(ch[0..r.prefix_len], &th.data, .{});
            const binder = H.binder(fin_key, &th);
            @memcpy(ch[r.binder_offset..][0..binder_len], &binder);
        },
    }

    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(out[0..frame.header_len]);
    // Retain the offered PSK so processServerHello can use it as the early
    // secret if the server selects it. The caller's PSK and identity bytes
    // must outlive the handshake.
    self.offered_psk = psk;
    self.offered_psk_identity = identity;
    self.offered_psk_obfuscated_ticket_age = obfuscated_ticket_age;
    self.offered_psk_cipher_suite = suite;
    self.offered_psk_kind = psk_kind;
    self.offered_psk_alpn = ticket_alpn;

    // 0-RTT (RFC 8446 §4.2.10, §7.1): if the caller opted in and the ticket
    // permits early data, derive the client_early_traffic_secret over the
    // FULL ClientHello transcript and install an early-traffic RecordLayer.
    // The caller uses sendEarlyData() to send 0-RTT data before the server
    // Finished. Replay risk: 0-RTT data is replayable; the caller is
    // responsible for replay-safe policy (disabled by default).
    if (offer_early_data) {
        switch (suite) {
            .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
                const H = hkdf.HkdfSha256;
                const early = H.pskEarlySecret(psk);
                var th: H.TranscriptHash = undefined;
                Sha256.hash(ch, &th.data, .{});
                const early_traffic = H.clientEarlyTrafficSecret(early, &th);
                if (self.traffic_secret_storage) |keep|
                    keep.setClientEarly(early_traffic.data[0..H.prk_len]);
                self.early_tx = try H.makeRecordLayer(suite, early_traffic);
            },
            .aes_256_gcm_sha384 => {
                const H = hkdf.HkdfSha384;
                const early = H.pskEarlySecret(psk);
                var th: H.TranscriptHash = undefined;
                Sha384.hash(ch, &th.data, .{});
                const early_traffic = H.clientEarlyTrafficSecret(early, &th);
                if (self.traffic_secret_storage) |keep|
                    keep.setClientEarly(early_traffic.data[0..H.prk_len]);
                self.early_tx = try H.makeRecordLayer(suite, early_traffic);
            },
        }
    }

    self.injectClientHello(ch);
    self.pending_write.mark();
    return out[0 .. frame.header_len + ch.len];
}

/// Low-level: absorb a pre-built ClientHello handshake message into the
/// transcript and advance start -> wait_sh. For callers that build their own
/// ClientHello (and tests driving fixed vectors); most use start() instead.
pub fn injectClientHello(self: *ClientHandshake, client_hello_msg: []const u8) void {
    assert(self.state == .start);
    self.legacy_session_id.clear();
    self.offered_suites.clear();
    self.offered_signature_schemes.clear();
    self.offered_cert_signature_schemes.clear();
    self.offered_extensions = .empty;
    self.offered_groups = .empty;
    self.offered_key_shares = .empty;
    const parsed = client_hello.parse(client_hello_msg, .{}) catch null;
    if (parsed) |ch| {
        self.legacy_session_id.appendSlice(ch.legacy_session_id) catch
            self.legacy_session_id.clear();
        var i: usize = 0;
        while (i < ch.cipher_suites.len) : (i += 2) {
            const wire_suite = memx.readInt(u16, ch.cipher_suites[i..][0..2]);
            const suite = CipherSuite.fromWire(wire_suite) orelse continue;
            self.offered_suites.append(suite) catch break;
        }
        i = 0;
        self.offered_extensions = ch.offered_extensions;
        self.offered_groups = ch.groups;
        if (ch.public_key != null) self.offered_key_shares.insert(.x25519);
        if (ch.public_key_p256 != null) self.offered_key_shares.insert(.secp256r1);
        if (ch.public_key_p384 != null) self.offered_key_shares.insert(.secp384r1);
        for (ch.hybrid_key_shares.constSlice()) |share| {
            self.offered_key_shares.insert(share.group);
        }
        while (i < ch.signature_schemes.len) : (i += 2) {
            const wire_scheme = memx.readInt(u16, ch.signature_schemes[i..][0..2]);
            const scheme: SignatureScheme = @fromBackingInt(wire_scheme);
            if (!capabilities.supportsCertificateVerifyScheme(scheme)) continue;
            if (mem.findScalar(
                SignatureScheme,
                self.offered_signature_schemes.constSlice(),
                scheme,
            ) != null) continue;
            self.offered_signature_schemes.append(scheme) catch unreachable;
        }
        self.offered_cert_signature_schemes.capture(ch.certificateSignatureSchemes());
    } else {
        self.offered_signature_schemes.appendSlice(
            capabilities.current.certificate_verify_schemes,
        ) catch unreachable;
        self.offered_cert_signature_schemes.captureSchemes(
            capabilities.current.certificate_signature_schemes,
        );
    }
    self.suite.update(client_hello_msg);
    self.state = .wait_sh;
}

/// What a handled inbound record yielded. The same type covers both the
/// handshake and connected phases.
pub const Event = union(enum) {
    /// Decrypted application data (a slice into the caller's record buffer).
    application_data: []const u8,
    /// A record that MUST be written to the transport: the client Finished
    /// during the handshake, or a KeyUpdate response. Written into `out`.
    write: []const u8,
    /// The peer's KeyUpdate ratcheted one or both traffic keys. The caller
    /// must reinstall kTLS keys (or otherwise rotate) before sending or
    /// receiving more application data. RFC 8446 §4.6.3, §7.2.
    key_update: KeyUpdateEvent,
    /// The server sent a NewSessionTicket post-handshake. The caller may call
    /// `deriveSessionTicket` to obtain a storable `SessionTicket` (identity +
    /// PSK + age/lifetime). The parsed fields borrow the caller's record
    /// buffer; copy what you need before the next `handleRecord`. RFC 8446
    /// §4.6.1.
    new_session_ticket: NewSessionTicket,
    /// Handled internally; nothing for the caller to do.
    none,
    /// The peer sent close_notify.
    closed,
};

/// Connected-state receive result. This path owns only RX state, so callers can
/// process inbound records while an unrelated TX record remains in flight.
pub const ReceiveEvent = union(enum) {
    application_data: []const u8,
    /// The RX key is already ratcheted. For `update_requested`, the caller MUST
    /// send `update_not_requested` before its next application-data record.
    /// RFC 8446 §4.6.3, §7.2.
    key_update: KeyUpdateRequest,
    new_session_ticket: NewSessionTicket,
    none,
    closed,
};

/// Surfaced when a peer KeyUpdate changes one or both traffic-key epochs.
/// RFC 8446 §4.6.3. For kTLS callers: `rx` means the kernel RX path is paused
/// (EKEYEXPIRED) until the new key is installed via `setsockopt(TLS_RX)`;
/// `tx` means the caller must reinstall `TLS_TX` after writing `response` and
/// calling `completeWrite()`.
pub const KeyUpdateEvent = struct {
    /// Record to send first (the KeyUpdate response), or null if the peer sent
    /// `update_not_requested` and no response is needed. The caller MUST write
    /// this to the transport and call `completeWrite()` before reinstalling
    /// `TLS_TX`. The response is encrypted under the OLD TX key — the engine
    /// ratchets TX inside `sendKeyUpdate` after encryption.
    response: ?[]const u8,
    /// RX traffic key was ratcheted — caller must reinstall `TLS_RX`.
    rx: bool,
    /// TX traffic key was ratcheted (we are sending a KeyUpdate response) —
    /// caller must reinstall `TLS_TX` after writing `response` and calling
    /// `completeWrite()`.
    tx: bool,
};

pub const HandleError = ProcessError || ReceiveError || SendError || error{PendingWrite};

/// True once the handshake completes and application keys are installed.
pub fn isConnected(self: *const ClientHandshake) bool {
    return self.state == .connected;
}

/// True while wire bytes returned by the engine still await transport
/// acknowledgement through `completeWrite()`.
pub fn hasPendingWrite(self: *const ClientHandshake) bool {
    return self.pending_write.isPending();
}

/// RFC 8446 §4.6.3 — true after receiving update_requested until the required
/// update_not_requested response has been generated.
pub fn hasPendingKeyUpdateResponse(self: *const ClientHandshake) bool {
    return self.key_update_obligation == .response_owed;
}

/// Feed one complete TLS record to the engine and get back what to do. This is
/// the single inbound entry point for the whole connection: during the
/// handshake it drives the flight (auto-emitting the client Finished as
/// `.write` when the server's flight completes); once connected it returns
/// decrypted application data, handles post-handshake control messages
/// (KeyUpdate), and surfaces a KeyUpdate response as `.key_update`. `record` is
/// decrypted in place; `out` receives any record to send. RFC 8446 §5.
pub fn handleRecord(self: *ClientHandshake, record: []u8, out: []u8) HandleError!Event {
    if (self.pending_write.isPending()) return error.PendingWrite;
    const ev: Event = if (self.state == .connected)
        try self.handleConnected(record, out)
    else if (try self.processHandshakeRecord(record, out)) |bytes|
        .{ .write = bytes }
    else
        .none;
    if (ev == .write) self.pending_write.mark();
    if (ev == .key_update and ev.key_update.response != null) self.pending_write.mark();
    return ev;
}

pub const AlertError = RecordLayer.EncryptError || error{PendingWrite};

/// Encode a TLS alert record (then completeWrite() once sent). Before handshake
/// keys exist this emits a plaintext alert record; after ServerHello it encrypts
/// the alert under the current send traffic key. RFC 8446 §6.
pub fn sendAlert(
    self: *ClientHandshake,
    description: alert.Description,
    out: []u8,
) AlertError![]const u8 {
    if (self.pending_write.isPending()) return error.PendingWrite;
    var msg: [2]u8 = undefined;
    const level: alert.Level = if (description == .close_notify) .warning else .fatal;
    _ = alert.encode(&msg, level, description) catch unreachable;

    const record = switch (self.state) {
        .start, .wait_sh => alert.plaintextRecord(&msg, out),
        else => try self.tx.encrypt(.alert, &msg, out),
    };
    self.pending_write.mark();
    return record;
}

/// Encrypt application data into a wire-ready record (then completeWrite() once
/// sent). RFC 8446 §5.2.
pub fn sendApplicationData(
    self: *ClientHandshake,
    plaintext: []const u8,
    out: []u8,
) SendError![]const u8 {
    return handshake.sendApplicationData(self, plaintext, out);
}

/// Send 0-RTT early data, encrypted under the client_early_traffic_secret.
/// Only valid after startWithPsk(..., offer_early_data=true) and before the
/// server Finished is verified. The caller MUST ensure 0-RTT is replay-safe;
/// 0-RTT data is not forward-secret and can be replayed by a network attacker.
/// RFC 8446 §4.2.10, §7.1. Returns the encrypted record (then completeWrite).
pub fn sendEarlyData(
    self: *ClientHandshake,
    plaintext: []const u8,
    out: []u8,
) SendError![]const u8 {
    if (self.early_tx == null) return error.BufferTooShort; // no early data offered
    if (self.pending_write.isPending()) return error.PendingWrite;
    const record = try self.early_tx.?.encrypt(.application_data, plaintext, out);
    self.pending_write.mark();
    return record;
}

pub fn sendPreparedApplicationData(
    self: *ClientHandshake,
    plaintext_len: usize,
    out: []u8,
) SendError![]const u8 {
    return handshake.sendPreparedApplicationData(self, plaintext_len, out);
}

/// Export the current client-write traffic key epoch for caller-owned kTLS TX setup.
pub fn txKtlsInfo(self: *const ClientHandshake) RecordLayer.KtlsInfo {
    assert(self.state == .connected);
    return self.tx.ktlsInfo();
}

/// Export the current server-write traffic key epoch for caller-owned kTLS RX setup.
pub fn rxKtlsInfo(self: *const ClientHandshake) RecordLayer.KtlsInfo {
    assert(self.state == .connected);
    return self.rx.ktlsInfo();
}

/// Derive a caller-storable `SessionTicket` (identity + PSK + age/lifetime
/// metadata) from a parsed NewSessionTicket received post-handshake. The PSK is
/// HKDF-Expand-Label(resumption_master_secret, "resumption", ticket_nonce,
/// Hash.length). RFC 8446 §4.6.1, §7.4/§7.5. Returns an error if the
/// handshake has not completed (no resumption_master_secret yet).
pub fn deriveSessionTicket(
    self: *const ClientHandshake,
    nst: NewSessionTicket,
) error{ NoResumptionSecret, TicketIdentityTooLong }!SessionTicket {
    assert(self.state == .connected);
    if (nst.ticket.len > 256) return error.TicketIdentityTooLong;
    var ticket: SessionTicket = .init(
        nst.ticket_age_add,
        nst.ticket_lifetime,
        .aes_128_gcm_sha256,
        nst.max_early_data_size,
    );
    ticket.identity.appendSliceAssumeCapacity(nst.ticket);
    // RFC 8446 §4.2.10 — record the issuing session's ALPN so a resumption
    // that accepts early_data can be checked against it (#162).
    ticket.alpn_protocol.appendSliceAssumeCapacity(self.selected_alpn.constSlice());
    switch (self.suite) {
        .buffering => return error.NoResumptionSecret,
        inline .sha256, .sha384 => |*s| {
            if (!s.resumption_master_valid) return error.NoResumptionSecret;
            var psk = @TypeOf(s.*).Hkdf.resumptionPsk(s.resumption_master, nst.ticket_nonce);
            defer psk.secureZero();
            ticket.psk.appendSliceAssumeCapacity(&psk.data);
            ticket.cipher_suite = s.aead;
        },
    }
    return ticket;
}

pub const ProcessError = frame.ParseError || RecordLayer.DecryptError ||
    ServerHelloError || HelloRetryRequestError || FlightError || SendError ||
    ClientFinishedError ||
    alert.ParseError ||
    error{ IncompleteRecord, UnexpectedRecord, UnexpectedMessage, PeerAlert };

// Handshake-phase inbound: drive the flight from one record, returning the
// client Finished to send when the flight completes, else null.
fn processHandshakeRecord(
    self: *ClientHandshake,
    record: []u8,
    out: []u8,
) ProcessError!?[]const u8 {
    const hdr = try frame.parseHeader(record);
    if (record.len < frame.header_len + hdr.length()) return error.IncompleteRecord;

    switch (hdr.content_type) {
        // RFC 8446 §D.4 — middlebox-compat ChangeCipherSpec is silently
        // dropped only after our first ClientHello and before the peer Finished.
        .change_cipher_spec => {
            if (self.state == .start or self.state == .send_finished) return error.UnexpectedRecord;
            try handshake.validateChangeCipherSpec(record[frame.header_len..][0..hdr.length()]);
            return null;
        },
        // ServerHello is the only handshake message that arrives unencrypted.
        // RFC 8446 §4.1.4: a HelloRetryRequest has the same wire type (0x02)
        // but a fixed Random value. Detect HRR before normal ServerHello
        // processing; if it is an HRR, generate ClientHello2 and stay in
        // wait_sh for the real ServerHello.
        .handshake => {
            if (self.state != .wait_sh) return error.UnexpectedRecord;
            if (hdr.length() == 0) return error.UnexpectedRecord;
            const msg = record[frame.header_len..][0..hdr.length()];
            if (try self.processHelloRetryRequest(msg, out)) |ch2| return ch2;
            try self.processServerHello(msg);
            return null;
        },
        // Encrypted records: decrypt with rx, then feed the server flight. rx
        // isn't installed until ServerHello, so reject app-data before wait_ee.
        .application_data => {
            if (self.state == .start or self.state == .wait_sh) return error.UnexpectedRecord;
            const dec = try handshake.decryptProtected(&self.rx, record);
            switch (dec.content_type) {
                .handshake => {
                    if (dec.content.len == 0) return error.UnexpectedMessage;
                    try self.processFlight(dec.content, self.policy);
                    return if (self.state == .send_finished) try self.clientFinished(out) else null;
                },
                .alert => {
                    const a = try alert.parse(dec.content);
                    if (a.isCloseNotify()) return null;
                    self.last_peer_alert = a;
                    return error.PeerAlert;
                },
                else => return error.UnexpectedRecord,
            }
        },
        .alert => {
            const a = try alert.parse(record[frame.header_len..][0..hdr.length()]);
            if (a.isCloseNotify()) return null;
            self.last_peer_alert = a;
            return error.PeerAlert;
        },
        else => return error.UnexpectedRecord,
    }
}

pub const ServerHelloError = server_hello.ParseError || aead.Error ||
    hybrid_kex.Error ||
    error{
        UnsupportedCipherSuite,
        IdentityElement,
        LibcryptoFailed,
        UnexpectedMessage,
    };

/// Errors from HelloRetryRequest processing and ClientHello2 generation.
pub const HelloRetryRequestError = server_hello.HrrParseError ||
    client_hello.RetryEncodeError || hybrid_kex.Error ||
    error{
        UnsupportedCipherSuite,
        UnsupportedKeyShareGroup,
        ClientHelloTooLarge,
        IllegalParameter,
        UnexpectedMessage,
        BufferTooShort,
    };

fn offeredSuite(self: *const ClientHandshake, suite: CipherSuite) bool {
    for (self.offered_suites.constSlice()) |offered| {
        if (offered == suite) return true;
    }
    return false;
}

fn retryPskOffer(
    self: *ClientHandshake,
    hrr_suite: CipherSuite,
) error{IllegalParameter}!?client_hello.RetryPsk {
    if (self.offered_psk == null) return null;
    // RFC 8446 §4.1.2 permits dropping PSKs incompatible with the cipher suite
    // selected by HelloRetryRequest.
    if (self.offered_psk_cipher_suite.hash() != hrr_suite.hash()) {
        self.offered_psk = null;
        self.offered_psk_identity = null;
        return null;
    }
    const identity = self.offered_psk_identity orelse return error.IllegalParameter;
    return .{
        .identity = identity,
        .obfuscated_ticket_age = self.offered_psk_obfuscated_ticket_age,
        .binder_len = switch (self.offered_psk_cipher_suite) {
            .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => 32,
            .aes_256_gcm_sha384 => 48,
        },
        .mode = .psk_dhe_ke,
    };
}

fn patchRetryBinderSha(
    comptime H: type,
    comptime Hash: type,
    initial_transcript: *const Hash,
    psk: []const u8,
    psk_kind: PskKind,
    encoded: client_hello.PskEncodeResult,
) void {
    assert(encoded.binder_len == H.prk_len);
    var transcript = initial_transcript.*;
    transcript.update(encoded.msg[0..encoded.prefix_len]);
    const digest = transcript.peek();
    var th: H.TranscriptHash = undefined;
    @memcpy(th.data[0..], digest[0..]);
    var early = H.pskEarlySecret(psk);
    defer early.secureZero();
    var binder_key = H.binderKey(early, psk_kind);
    defer binder_key.secureZero();
    var fin_key = H.finishedKey(.{ .data = binder_key.data });
    defer fin_key.secureZero();
    const binder = H.binder(fin_key, &th);
    @memcpy(encoded.msg[encoded.binder_offset..][0..encoded.binder_len], &binder);
}

fn patchRetryPskBinder(
    self: *const ClientHandshake,
    encoded: client_hello.PskEncodeResult,
) void {
    const psk = self.offered_psk orelse unreachable;
    switch (self.offered_psk_cipher_suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => switch (self.suite) {
            .sha256 => |*s| patchRetryBinderSha(
                hkdf.HkdfSha256,
                Sha256,
                &s.transcript,
                psk,
                self.offered_psk_kind,
                encoded,
            ),
            else => unreachable,
        },
        .aes_256_gcm_sha384 => switch (self.suite) {
            .sha384 => |*s| patchRetryBinderSha(
                hkdf.HkdfSha384,
                Sha384,
                &s.transcript,
                psk,
                self.offered_psk_kind,
                encoded,
            ),
            else => unreachable,
        },
    }
}

/// Check if `msg` is a HelloRetryRequest and, if so, process it: validate the
/// selected group and cipher suite, perform the RFC 8446 §4.4.1 transcript
/// collapse, generate ClientHello2 with only the selected group's key_share
/// (and cookie if present), and absorb it into the transcript. Returns a framed
/// ClientHello2 handshake record or null if `msg` is not an HRR. Stays in
/// wait_sh for the real ServerHello.
///
/// RFC 8446 §4.1.4, §4.4.1.
pub fn processHelloRetryRequest(
    self: *ClientHandshake,
    msg: []const u8,
    out: []u8,
) HelloRetryRequestError!?[]const u8 {
    assert(self.state == .wait_sh);
    // Fast path: if the Random field doesn't match the HRR sentinel, this is
    // a normal ServerHello. The Random is at offset 6 (after the 4-byte
    // handshake header + 2-byte legacy_version), but bounds-check first.
    if (msg.len < 6 + 32) return null;
    if (!mem.eql(u8, msg[6..][0..32], &server_hello.hello_retry_request_random))
        return null;

    // RFC 8446 §4.1.4: a second HelloRetryRequest is illegal. The client must
    // abort with unexpected_message.
    if (self.retry_selected_group != null) return error.UnexpectedMessage;

    const hrr = try server_hello.parseHelloRetryRequestWithSessionIdEcho(
        msg,
        self.legacy_session_id.constSlice(),
    );

    // Validate the cipher suite was offered in ClientHello1.
    if (!self.offeredSuite(hrr.cipher_suite)) return error.UnsupportedCipherSuite;

    // Validate the selected group is one we offered and support, but did not
    // already include as a KeyShareEntry in ClientHello1. RFC 8446 §4.2.8.
    const group = hrr.selected_group orelse return error.IllegalParameter;
    if (!self.offered_groups.contains(group)) return error.UnsupportedKeyShareGroup;
    if (self.offered_key_shares.contains(group)) return error.IllegalParameter;
    switch (group) {
        .x25519, .secp256r1, .secp384r1 => {},
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
        => {
            if (!capabilities.supportsHybridGroup(.client, group) or
                mem.findScalar(
                    NamedGroup,
                    self.hybrid.supported_groups,
                    group,
                ) == null)
            {
                return error.UnsupportedKeyShareGroup;
            }
            const spec = group.hybridSpec().?;
            if (spec.classical_group == .secp384r1 and self.keypairs.p384 == null)
                return error.UnsupportedKeyShareGroup;
        },
        else => return error.UnsupportedKeyShareGroup,
    }

    // #158 — this handler is transactional: every fallible step (ClientHello2
    // length check, hybrid key generation, PSK-offer retry, encoding) runs
    // before any committed state changes, and the Suite is restored on error.
    // A failed HRR leaves the client exactly in its pre-message wait_sh state,
    // so a retried HRR or the real ServerHello is processed under the original
    // invariants (self.suite still .buffering). There is deliberately no
    // terminal .failed state: retrying after BufferTooShort (larger out slice)
    // or IncompleteRecord is part of the API contract.
    if (out.len < frame.header_len) return error.BufferTooShort;
    const saved_suite = self.suite;
    errdefer self.suite = saved_suite;
    // retryPskOffer may drop an incompatible PSK offer; restore it on error.
    const saved_offered_psk = self.offered_psk;
    const saved_offered_psk_identity = self.offered_psk_identity;
    errdefer {
        self.offered_psk = saved_offered_psk;
        self.offered_psk_identity = saved_offered_psk_identity;
    }

    // Collapse the dual transcript to the negotiated hash's arm, carrying over
    // the hasher that already absorbed ClientHello1. RFC 8446 §4.4.1.
    const b = self.suite.buffering;
    self.suite = switch (hrr.cipher_suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => .{
            .sha256 = HashArm(hkdf.HkdfSha256, Sha256).init(b.sha256, hrr.cipher_suite),
        },
        .aes_256_gcm_sha384 => .{
            .sha384 = HashArm(hkdf.HkdfSha384, Sha384).init(b.sha384, hrr.cipher_suite),
        },
    };

    // RFC 8446 §4.4.1 transcript collapse:
    //   Transcript-Hash(ClientHello1, HelloRetryRequest, ... Mn) =
    //     Hash(message_hash || 00 00 Hash.length || Hash(ClientHello1) ||
    //          HelloRetryRequest || ... || Mn)
    // Reset the running hash, feed the synthetic message_hash, then feed HRR.
    switch (self.suite) {
        .sha256 => |*s| {
            const ch1_hash = s.transcript.peek();
            s.transcript = .init(.{});
            const synthetic = transcript_util.messageHashSynthetic(32, ch1_hash);
            s.transcript.update(&synthetic);
            s.transcript.update(msg);
        },
        .sha384 => |*s| {
            const ch1_hash = s.transcript.peek();
            s.transcript = .init(.{});
            const synthetic = transcript_util.messageHashSynthetic(48, ch1_hash);
            s.transcript.update(&synthetic);
            s.transcript.update(msg);
        },
        .buffering => unreachable,
    }

    // Generate ClientHello2 with only the selected group's key_share, leaving
    // room for the TLSPlaintext header. RFC 8446 §4.1.4, §5.1. A hybrid HRR
    // replaces any ClientHello1 ML-KEM key so the handle matches the new group;
    // the new key is generated into a local and committed only after
    // ClientHello2 encoding succeeds (#158).
    var hybrid_public: [hybrid_kex.max_client_share_len]u8 = undefined;
    var hybrid_share: ?client_hello.KemShare = null;
    var new_kem_key: ?hybrid_kex.ClientKeyPair = null;
    errdefer if (new_kem_key) |*key| key.deinit();
    if (group.hybridSpec() != null) {
        new_kem_key = try .generate(group);
        const public_key = try new_kem_key.?.publicKey(
            &self.keypairs,
            &hybrid_public,
        );
        hybrid_share = .{ .group = group, .data = public_key };
    }
    // A compatible PSK remains in ClientHello2 with a fresh binder over
    // ClientHello1 || HRR || Truncate(ClientHello2). RFC 8446 §4.2.11.2.
    const retry_psk = try self.retryPskOffer(hrr.cipher_suite);
    const encoded = try client_hello.encodeRetry(out[frame.header_len..], .{
        .random = self.random,
        .x25519_public_key = self.keypairs.x25519.public_key,
        .p256_public_key = self.keypairs.p256.public_key,
        .p384_public_key = if (self.keypairs.p384) |keypair| keypair.public_key else null,
        .selected_group = group,
        .cookie = hrr.cookie,
        .server_name = self.sniName(),
        .alpn_protocols = self.alpn_protocols,
        .hybrid_groups = self.hybrid.supported_groups,
        .hybrid_share = hybrid_share,
        .psk = retry_psk,
    });
    if (encoded.msg.len > frame.max_plaintext_len) return error.ClientHelloTooLarge;

    if (retry_psk != null) self.patchRetryPskBinder(encoded);

    // Encoding succeeded: commit the deferred state changes (#158). Nothing
    // below this point can fail.
    if (self.kem_key) |*key| key.deinit();
    self.kem_key = new_kem_key;
    new_kem_key = null;
    // RFC 8446 §4.1.4: 0-RTT is not compatible with HelloRetryRequest. A
    // client that offered early data MUST NOT send 0-RTT data after an HRR,
    // so invalidate the early-data offer now that ClientHello2 is committed.
    if (self.early_tx) |*early_tx| {
        early_tx.deinit();
        self.early_tx = null;
    }

    // The transcript covers the full ClientHello2, including the patched
    // binder, but not the record header. RFC 8446 §4.2.11.2, §4.4.1.
    self.suite.update(encoded.msg);
    const header: frame.Header = .init(.handshake, @intCast(encoded.msg.len));
    header.write(out[0..frame.header_len]);

    self.retry_selected_group = group;
    // Stay in wait_sh for the real ServerHello.
    return out[0 .. frame.header_len + encoded.msg.len];
}

/// Process the server's ServerHello: parse it, absorb it into the transcript,
/// compute the DHE shared secret, and install the handshake-traffic keys.
/// RFC 8446 §4.1.3, §7.1. Advances wait_sh -> wait_ee.
pub fn processServerHello(self: *ClientHandshake, msg: []const u8) ServerHelloError!void {
    assert(self.state == .wait_sh);
    var sh: server_hello.ServerHello = undefined;
    try server_hello.parseWithSessionIdEcho(msg, self.legacy_session_id.constSlice(), &sh);
    if (!self.offeredSuite(sh.cipher_suite)) return error.UnsupportedCipherSuite;
    if (!self.offered_groups.contains(sh.key_share.group())) return error.UnsupportedKeyShareGroup;

    // #158 — this handler is transactional: the Suite is a plain copyable
    // value (the libcrypto hash contexts are stack structs), so snapshot it
    // before the collapse and restore it if any later step (key exchange, PSK
    // validation, handshake-key derivation) fails. A rejected ServerHello
    // leaves the client exactly in its pre-message wait_sh state; there is
    // deliberately no terminal .failed state, so a later ServerHello/HRR must
    // still find self.suite in its original arm.
    const saved_suite = self.suite;
    errdefer self.suite = saved_suite;

    if (self.retry_selected_group) |hrr_group| {
        // Post-HRR ServerHello: the suite is already collapsed, and the
        // cipher suite and key_share group must match the HRR.
        // RFC 8446 §4.1.3: the server MUST select the same cipher suite in
        // the HelloRetryRequest and the ServerHello.
        const hrr_suite = switch (self.suite) {
            .sha256 => |s| s.aead,
            .sha384 => |s| s.aead,
            .buffering => unreachable,
        };
        if (sh.cipher_suite != hrr_suite) return error.IllegalParameter;
        if (sh.key_share.group() != hrr_group) return error.IllegalParameter;
    } else {
        // First (and only) ServerHello with no prior HRR: collapse the dual
        // transcript to the negotiated hash's arm.
        const b = self.suite.buffering;
        self.suite = switch (sh.cipher_suite) {
            .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => .{
                .sha256 = HashArm(hkdf.HkdfSha256, Sha256).init(b.sha256, sh.cipher_suite),
            },
            .aes_256_gcm_sha384 => .{
                .sha384 = HashArm(hkdf.HkdfSha384, Sha384).init(b.sha384, sh.cipher_suite),
            },
        };
    }

    self.suite.update(msg); // transcript now covers ... || ServerHello
    var dhe: [80]u8 = undefined;
    const dhe_len: usize = switch (sh.key_share) {
        .x25519 => |key| blk: {
            try x25519.sharedSecret(self.keypairs.x25519.secret_key, key, dhe[0..32]);
            break :blk @as(usize, 32);
        },
        .secp256r1 => |key| blk: {
            try p256.sharedSecret(self.keypairs.p256.secret_key, key, dhe[0..32]);
            break :blk @as(usize, 32);
        },
        .secp384r1 => |key| blk: {
            const keypair = if (self.keypairs.p384) |*pair| pair else unreachable;
            try p384.sharedSecret(keypair.secret_key, key, dhe[0..48]);
            break :blk @as(usize, 48);
        },
        // RFC 10024 §4.2-§4.3 — tls validates/splits the selected server
        // share, derives both components, and combines them in group order.
        // Pointer capture avoids the Zig x86_64 large-union bug from #65.
        .kem => |*k| blk: {
            const client_key = if (self.kem_key) |*key| key else return error.UnexpectedMessage;
            if (client_key.group != k.group) return error.UnexpectedMessage;
            var secret: [hybrid_kex.max_shared_secret_len]u8 = undefined;
            defer crypto.secureZero(u8, &secret);
            const shared = try hybrid_kex.decapsulate(
                client_key,
                k.data.constSlice(),
                &self.keypairs,
                &secret,
            );
            @memcpy(dhe[0..shared.len], shared);
            break :blk shared.len;
        },
    };
    defer crypto.secureZero(u8, dhe[0..dhe_len]);
    // PSK resumption (RFC 8446 §4.2.11): if the server selected our offered
    // PSK, use it as the early secret. tls offers a single identity, so the
    // selected index must be 0.
    const psk: ?[]const u8 = if (sh.selected_identity) |idx| blk: {
        if (idx != 0) return error.IllegalParameter;
        if (self.offered_psk == null) return error.UnexpectedExtension;
        if (self.offered_psk_cipher_suite.hash() != sh.cipher_suite.hash())
            return error.IllegalParameter;
        break :blk self.offered_psk;
    } else null;
    const keys = try deriveHandshakeKeys(
        &self.suite,
        dhe[0..dhe_len],
        psk,
        self.traffic_secret_storage,
    );
    // Commit only after every fallible step succeeded (#158).
    self.server_selected_psk = sh.selected_identity != null;
    self.rx = keys.rx;
    self.tx = keys.tx;
    self.state = .wait_ee;
}

pub const FlightError = error{
    UnexpectedMessage,
    UnexpectedEof,
    CertificateKeyTooLarge,
    HandshakeBufferTooShort,
    // RFC 8446 §4.2.10 — accepted 0-RTT under a cipher suite or ALPN that
    // differs from the ticket's (#162).
    IllegalParameter,
} ||
    encrypted_extensions.ParseError ||
    certificate_request.ParseError ||
    certificate.ParseError ||
    certificate.VerifyError ||
    finished.VerifyError;

/// Process the server's encrypted flight: EncryptedExtensions, Certificate,
/// CertificateVerify, Finished. `payload` is the decrypted handshake content,
/// commonly carrying all four messages coalesced in one record.
///
/// Each message is absorbed into the transcript, and the two verifications run
/// against the transcript snapshotted *before* the message they cover is
/// absorbed (CV signature: through Certificate; Finished MAC: through CV).
/// RFC 8446 §4.3-§4.4. Advances wait_ee -> connected.
///
/// The flight may be split across records at message boundaries (openssl sends
/// one message per record): self.state persists and each call resumes. A
/// single handshake message must still fit within one payload — message-
/// spanning-records reassembly is not yet supported.
pub fn processFlight(
    self: *ClientHandshake,
    payload: []const u8,
    policy: certificate.Policy,
) FlightError!void {
    if (self.handshake_buf.len != 0) {
        try self.appendHandshakeFragment(payload);
        return self.processFlightBuffer(policy);
    }
    return self.processFlightBytes(payload, policy);
}

fn processFlightBytes(
    self: *ClientHandshake,
    payload: []const u8,
    policy: certificate.Policy,
) FlightError!void {
    if (payload.len == 0) return error.UnexpectedMessage;
    var hr: HandshakeReader = .init(payload);
    while (true) {
        const msg = hr.next() catch |err| switch (err) {
            error.UnexpectedEof => {
                try self.stashHandshakeFragment(payload[hr.r.end..]);
                return;
            },
        } orelse return;
        try self.processFlightMessage(msg, policy);
        if (self.state == .send_finished) {
            if (hr.r.remaining().len != 0) return error.UnexpectedMessage;
            return;
        }
    }
}

fn processFlightBuffer(self: *ClientHandshake, policy: certificate.Policy) FlightError!void {
    var hr: HandshakeReader = .init(self.handshake_buf.constSlice());
    while (true) {
        const msg = hr.next() catch |err| switch (err) {
            error.UnexpectedEof => {
                const partial = self.handshake_buf.constSlice()[hr.r.end..];
                self.handshake_buf.retainFrom(partial) catch unreachable;
                return;
            },
        } orelse {
            self.handshake_buf.clear();
            return;
        };
        try self.processFlightMessage(msg, policy);
        if (self.state == .send_finished) {
            if (hr.r.remaining().len != 0) return error.UnexpectedMessage;
            self.handshake_buf.clear();
            return;
        }
    }
}

fn processServerCertificate(
    self: *ClientHandshake,
    msg: HandshakeReader.Message,
    policy: certificate.Policy,
) FlightError!void {
    if (msg.type != .certificate) return error.UnexpectedMessage;
    var effective_schemes: [
        signature.max_certificate_signature_schemes
    ]SignatureScheme = undefined;
    var effective_policy = policy;
    effective_policy.certificate_signature_schemes =
        self.offered_cert_signature_schemes.intersect(
            policy.certificate_signature_schemes,
            &effective_schemes,
        );
    // Extract and copy the leaf public key now; it must survive until
    // CertificateVerify, which may arrive in a later record.
    const pk = try certificate.parse(msg.raw, effective_policy);
    try self.retainPeerCertificate(msg.raw);
    self.leaf_pub_key.clear();
    self.leaf_pub_key.appendSlice(pk) catch return error.CertificateKeyTooLarge;
    self.server_flight_progress = .certificate_verified;
    self.suite.update(msg.raw);
    self.state = .wait_cv;
}

fn retainPeerCertificate(
    self: *ClientHandshake,
    msg: []const u8,
) error{HandshakeBufferTooShort}!void {
    if (self.peer_certificate.buffer.len == 0) return;
    self.peer_certificate.retainFrom(msg) catch return error.HandshakeBufferTooShort;
    self.peer_chain.clear();

    var r: wiremod.Reader = .init(self.peer_certificate.constSlice());
    r.assumeSkip(4); // Handshake header already validated by certificate.parse.
    r.assumeSkip(r.assumeRead(u8)); // certificate_request_context
    const list_len = r.assumeRead(u24);
    const list_end = r.end + list_len;
    while (r.end < list_end) {
        const cert_len = r.assumeRead(u24);
        const cert_der = r.assumeReadSlice(cert_len);
        r.assumeSkip(r.assumeRead(u16)); // CertificateEntry.extensions
        self.peer_chain.append(cert_der) catch unreachable;
    }
    assert(r.end == list_end);
}

fn saveServerFinishedHash(self: *ClientHandshake) void {
    self.server_finished_hash_len = writeTranscriptHash(&self.suite, &self.server_finished_hash);
}

fn processFlightMessage(
    self: *ClientHandshake,
    msg: HandshakeReader.Message,
    policy: certificate.Policy,
) FlightError!void {
    switch (self.state) {
        .wait_ee => {
            if (msg.type != .encrypted_extensions) return error.UnexpectedMessage;
            const ee = try encrypted_extensions.parse(msg.raw, self.alpn_protocols, .{
                .offered_extensions = self.offered_extensions,
                .allowed_extensions = self.extra_extensions,
                .received = self.peer_extensions,
                .required_extensions = self.required_extensions,
                .missing_out = &self.missing_extension,
            });
            if (ee.alpn_protocol) |protocol| {
                self.selected_alpn.clear();
                self.selected_alpn.appendSliceAssumeCapacity(protocol);
            }
            // RFC 8446 §4.2.10, §4.5 — accepting 0-RTT requires our PSK,
            // installed early keys, and no HelloRetryRequest. Otherwise the
            // client could report acceptance without being able to send EOED.
            if (ee.early_data_accepted) {
                if (!self.server_selected_psk or
                    self.early_tx == null or
                    self.retry_selected_group != null)
                {
                    return error.UnexpectedMessage;
                }
                // RFC 8446 §4.2.10 — when the server accepts early_data, the
                // negotiated cipher suite (full identity, not just the HKDF
                // hash) and the selected ALPN MUST equal the ticket's; a
                // server whose preferences drifted must decline early data
                // instead. Abort with illegal_parameter on mismatch (#162).
                if (self.cipherSuite() != self.offered_psk_cipher_suite)
                    return error.IllegalParameter;
                const ee_alpn: []const u8 = ee.alpn_protocol orelse "";
                if (!mem.eql(u8, ee_alpn, self.offered_psk_alpn))
                    return error.IllegalParameter;
                self.server_accepted_early_data = true;
            } else {
                self.server_accepted_early_data = false;
                if (self.early_tx != null) {
                    self.early_tx.?.deinit();
                    self.early_tx = null;
                }
            }
            self.suite.update(msg.raw);
            self.state = .wait_cert_or_cr;
        },
        .wait_cert_or_cr => switch (msg.type) {
            .certificate_request => {
                const cr = try certificate_request.parse(msg.raw);
                if (cr.request_context.len != 0) return error.UnexpectedCertificateRequestContext;
                self.certificate_request_context.clear();
                self.certificate_request_context.appendSlice(cr.request_context) catch unreachable;
                // Capture the server-offered signature schemes so clientFinished
                // can reject a signer whose scheme the server did not offer
                // (RFC 8446 §4.4.3).
                self.offered_cr_signature_schemes.clear();
                var it = cr.schemeIterator();
                while (try it.next()) |scheme| {
                    self.offered_cr_signature_schemes.append(scheme) catch
                        return error.HandshakeBufferTooShort;
                }
                self.received_certificate_request = true;
                self.suite.update(msg.raw);
                self.state = .wait_cert;
            },
            .certificate => try self.processServerCertificate(msg, policy),
            // PSK resumption (psk_dhe_ke without server Certificate): the
            // server sends Finished directly after EncryptedExtensions.
            // RFC 8446 §4.1.3, §2.2. Only legal when the server selected our
            // offered PSK — a declined-PSK client gets pure-DHE keys and must
            // receive a full authenticated flight (Certificate + CV).
            .finished => {
                if (!self.server_selected_psk) return error.UnexpectedMessage;
                verifyServerFinished(&self.suite, msg.raw) catch return error.InvalidVerifyData;
                self.server_flight_progress = .finished_verified;
                self.suite.update(msg.raw);
                self.saveServerFinishedHash();
                self.state = .send_finished;
            },
            else => return error.UnexpectedMessage,
        },
        .wait_cert => try self.processServerCertificate(msg, policy),
        .wait_cv => {
            if (msg.type != .certificate_verify) return error.UnexpectedMessage;
            if (self.server_flight_progress != .certificate_verified)
                return error.UnexpectedMessage;
            try verifyCertificate(
                &self.suite,
                msg.raw,
                self.leaf_pub_key.constSlice(),
                self.offered_signature_schemes.constSlice(),
            );
            self.server_flight_progress = .certificate_verify_verified;
            self.suite.update(msg.raw);
            self.state = .wait_finished;
        },
        .wait_finished => {
            if (msg.type != .finished) return error.UnexpectedMessage;
            if (self.server_flight_progress != .certificate_verify_verified)
                return error.UnexpectedMessage;
            try verifyServerFinished(&self.suite, msg.raw);
            self.server_flight_progress = .finished_verified;
            self.suite.update(msg.raw);
            self.saveServerFinishedHash();
            self.state = .send_finished;
        },
        else => return error.UnexpectedMessage,
    }
}

fn appendHandshakeFragment(self: *ClientHandshake, payload: []const u8) FlightError!void {
    self.handshake_buf.appendSlice(payload) catch return error.HandshakeBufferTooShort;
}

fn stashHandshakeFragment(self: *ClientHandshake, fragment: []const u8) FlightError!void {
    if (self.handshake_buf.buffer.len == 0) return error.UnexpectedEof;
    self.handshake_buf.clear();
    self.handshake_buf.appendSlice(fragment) catch return error.HandshakeBufferTooShort;
}

/// Errors from encrypting an outbound record into the caller's buffer.
pub const SendError = RecordLayer.EncryptError || error{
    PendingWrite,
    PendingKeyUpdateResponse,
    UnexpectedMessage,
};

/// Produce the client Finished as a wire-ready (encrypted) record and promote
/// to application traffic keys. RFC 8446 §4.4.4, §7.1. Advances
/// send_finished -> connected.
///
/// The Finished is encrypted under the still-active handshake-traffic key, then
/// rx/tx are swapped to application-traffic keys. After this returns, both
/// directions carry application data. `out` receives the encrypted record and
/// the returned slice is the bytes to send.
pub const ClientFinishedError = SendError || signature.SignError || aead.Error || error{
    UnexpectedMessage,
    SignatureSchemeNotOffered,
    BufferTooShort,
    /// The bare-message path cannot carry a 0-RTT handshake: EndOfEarlyData
    /// travels under the early traffic key and RFC 9001 §5 omits it from the
    /// handshake entirely. Not implemented, not a peer fault, and deliberately
    /// not `UnexpectedMessage` - a caller that forwards this to
    /// `alert.alertForError` gets `internal_error`, not an alert that blames a
    /// legal handshake.
    EarlyDataUnsupported,
};

/// Produce the client Finished as a wire-ready (encrypted) record and promote
/// to application traffic keys. RFC 8446 §4.4.4, §7.1. Advances
/// send_finished -> connected.
///
/// The plaintext flight is [Certificate] [CertificateVerify] Finished, all
/// encrypted under the still-active handshake-traffic key, then rx/tx are
/// promoted to application-traffic keys. The optional Certificate +
/// CertificateVerify carry client authentication when the server sent
/// CertificateRequest and the client has credentials (RFC 8446 §4.4.2,
/// §4.4.3). A client with no credentials sends an empty Certificate, matching
/// the pre-client-auth behavior. `out` receives the encrypted record. Any
/// error is terminal for this handshake because flight assembly advances the
/// transcript; send an alert when possible, then deinit.
///
/// A successful call installs application keys without transport I/O.
/// The caller can then use receiveRecord before Finished reaches the peer.
pub fn clientFinished(self: *ClientHandshake, out: []u8) ClientFinishedError![]const u8 {
    assert(self.state == .send_finished);
    if (self.server_flight_progress != .finished_verified) return error.UnexpectedMessage;
    if (self.server_finished_hash_len == 0) return error.UnexpectedMessage;

    // RFC 8446 §4.5 — if the server accepted 0-RTT (EE included early_data),
    // the client MUST send EndOfEarlyData after the server Finished and before
    // its own Finished. EndOfEarlyData is encrypted under the
    // client_early_traffic_secret (early_tx) and is the last record under the
    // early traffic key. The Finished is then encrypted under the handshake
    // traffic key. Both records are coalesced in the output buffer.
    var out_pos: usize = 0;
    if (self.server_accepted_early_data) {
        if (self.early_tx) |*early_tx| {
            // EndOfEarlyData: handshake type 0x05, empty body (4 bytes total).
            const eoe_msg: [4]u8 = .{
                @backingInt(HandshakeType.end_of_early_data),
                0,
                0,
                0,
            };
            // Absorb EndOfEarlyData into the transcript before the Finished
            // is computed (RFC 8446 §4.5).
            self.suite.update(&eoe_msg);
            const eoe_record = early_tx.encrypt(
                .handshake,
                &eoe_msg,
                out[out_pos..],
            ) catch return error.BufferTooShort;
            out_pos += eoe_record.len;
            early_tx.deinit();
            self.early_tx = null;
        }
    } else if (self.early_tx != null) {
        // Server declined 0-RTT: early_tx was already cleared in wait_ee, but
        // clean up defensively if it's still set.
        self.early_tx.?.deinit();
        self.early_tx = null;
    }

    // The whole client flight (Certificate [+ CertificateVerify] + Finished)
    // is encrypted into one record, so the plaintext is bounded by the record
    // plaintext limit. RFC 8446 §5.2.
    var plain_buf: [frame.max_plaintext_len]u8 = undefined;
    defer crypto.secureZero(u8, &plain_buf);
    var flight = try self.assembleClientFlight(&plain_buf);
    errdefer {
        flight.keys.tx.deinit();
        flight.keys.rx.deinit();
    }

    // Encrypt under the handshake-traffic key that is still installed, then
    // promote: the Finished is the last handshake-protected message.
    const record = self.tx.encrypt(
        .handshake,
        flight.plaintext,
        out[out_pos..],
    ) catch return error.BufferTooShort;
    self.promoteToApplicationKeys(flight.keys);
    return out[0 .. out_pos + record.len];
}

/// Assemble [Certificate] [CertificateVerify] Finished into `scratch` and
/// derive the application traffic keys. Does not encrypt and does not promote:
/// the record path encrypts the plaintext with the handshake keys and then
/// calls `promoteToApplicationKeys`, and the bare-message path does the same
/// without a record.
///
/// Shared by `clientFinished` and `clientFinishedMessage` so the two entry
/// points cannot drift.
fn assembleClientFlight(
    self: *ClientHandshake,
    scratch: []u8,
) ClientFinishedError!struct {
    plaintext: []const u8,
    keys: HandshakeKeys.WithFinished,
} {
    var plain_len: usize = 0;

    if (self.received_certificate_request) {
        const creds = self.client_credentials;
        const ctx = self.certificate_request_context.constSlice();

        // Certificate: real chain when credentials are configured, empty
        // otherwise (existing behavior). RFC 8446 §4.4.2.
        const cert = if (creds) |c|
            c.chain.encode(scratch[plain_len..], ctx) catch
                return error.BufferTooShort
        else
            certificate.encode(
                scratch[plain_len..],
                ctx,
                &.{},
            ) catch unreachable;
        self.suite.update(cert);
        plain_len += cert.len;

        // CertificateVerify only when the client has a signer. RFC 8446 §4.4.3:
        // the signature scheme MUST be one the server offered in the
        // CertificateRequest, and the signature is over
        // client_context || transcript_hash (through Certificate).
        if (creds) |c| {
            if (mem.findScalar(
                SignatureScheme,
                self.offered_cr_signature_schemes.constSlice(),
                c.signer.scheme,
            ) == null) return error.SignatureSchemeNotOffered;

            const cv_ctx_len = certificate.client_certificate_verify_context.len;
            var cv_input: [cv_ctx_len + 48]u8 = undefined;
            cv_input[0..cv_ctx_len].* = certificate.client_certificate_verify_context.*;
            const th_len: usize = switch (self.suite) {
                .buffering => unreachable,
                inline .sha256, .sha384 => |*s| blk: {
                    const th = s.transcript.peek();
                    @memcpy(cv_input[cv_ctx_len..][0..th.len], &th);
                    break :blk th.len;
                },
            };
            var sig_buf: [512]u8 = undefined;
            const sig = c.signer.sign(
                c.signer.context,
                cv_input[0 .. cv_ctx_len + th_len],
                &sig_buf,
            ) catch |err| return switch (err) {
                error.BufferTooShort => error.BufferTooShort,
                else => |e| e,
            };
            const cv = certificate.encodeCertificateVerify(
                scratch[plain_len..],
                c.signer.scheme,
                sig,
            ) catch return error.BufferTooShort;
            self.suite.update(cv);
            plain_len += cv.len;
        }
    }

    var keys = finishHandshake(
        &self.suite,
        scratch[plain_len..],
        self.server_finished_hash[0..self.server_finished_hash_len],
        self.traffic_secret_storage,
    ) catch |err| return switch (err) {
        error.BufferTooShort => error.BufferTooShort,
        else => |e| e,
    };
    errdefer {
        keys.tx.deinit();
        keys.rx.deinit();
    }
    plain_len += keys.finished.len;
    return .{ .plaintext = scratch[0..plain_len], .keys = keys };
}

/// Swap the handshake traffic layers for the application ones. The Finished is
/// the last handshake-protected message; after this both directions carry
/// application data.
fn promoteToApplicationKeys(
    self: *ClientHandshake,
    keys: HandshakeKeys.WithFinished,
) void {
    self.tx.deinit();
    self.rx.deinit();
    self.tx = keys.tx;
    self.rx = keys.rx;
    self.state = .connected;
}

/// Produce the client Finished as a bare handshake message and promote to
/// application traffic keys. The wire framing and encryption belong to the
/// caller: QUIC places these bytes in a CRYPTO frame. RFC 8446 §4.4.4, §7.1.
///
/// Same state machine as `clientFinished`: both assemble the flight through
/// `assembleClientFlight`, so the two entry points cannot drift. `out`
/// receives the plaintext flight, which is [Certificate] [CertificateVerify]
/// Finished, and the returned slice is exactly what `clientFinished` would
/// encrypt into a record.
///
/// 0-RTT is rejected with `error.EarlyDataUnsupported`: EndOfEarlyData travels
/// under the early traffic key and is not part of this plaintext flight
/// (RFC 9001 §5 omits it entirely). This is a missing feature in the bare
/// path, not a peer protocol error.
pub fn clientFinishedMessage(
    self: *ClientHandshake,
    out: []u8,
) ClientFinishedError![]const u8 {
    assert(self.state == .send_finished);
    if (self.server_flight_progress != .finished_verified) return error.UnexpectedMessage;
    if (self.server_finished_hash_len == 0) return error.UnexpectedMessage;
    if (self.server_accepted_early_data) return error.EarlyDataUnsupported;
    if (self.early_tx != null) {
        self.early_tx.?.deinit();
        self.early_tx = null;
    }

    var flight = try self.assembleClientFlight(out);
    errdefer {
        flight.keys.tx.deinit();
        flight.keys.rx.deinit();
    }
    self.promoteToApplicationKeys(flight.keys);
    return flight.plaintext;
}

pub const ReceiveError = RecordLayer.DecryptError || alert.ParseError ||
    NewSessionTicket.ParseError ||
    error{
        UnexpectedEof,
        UnexpectedRecord,
        UnexpectedMessage,
        IllegalParameter,
        TooManyKeyUpdates,
        TooManyNewSessionTickets,
        PeerAlert,
    };

/// Process one connected-state record without touching TX state or the
/// pending-write latch. The caller owns any KeyUpdate response. This permits a
/// full-duplex driver to continue RX while a TX record drains. RFC 8446 §4.6.3.
pub fn receiveRecord(self: *ClientHandshake, record: []u8) ReceiveError!ReceiveEvent {
    assert(self.state == .connected);
    const dec = try handshake.decryptProtected(&self.rx, record);
    return self.receivePlaintextRecord(dec.content_type, dec.content);
}

/// Process one complete record already decrypted by Linux kTLS. Call exactly
/// once per `TLS_GET_RECORD_TYPE` result; the record boundary is security-
/// relevant for KeyUpdate. The kernel owns record sequence advancement.
pub fn receiveKtlsRecord(
    self: *ClientHandshake,
    content_type: frame.ContentType,
    content: []u8,
) ReceiveError!ReceiveEvent {
    assert(self.state == .connected);
    return self.receivePlaintextRecord(content_type, content);
}

fn receivePlaintextRecord(
    self: *ClientHandshake,
    content_type: frame.ContentType,
    content: []u8,
) ReceiveError!ReceiveEvent {
    switch (content_type) {
        .application_data => {
            if (content.len > 0) {
                self.post_handshake_key_update_count = 0;
                self.post_handshake_new_session_ticket_count = 0;
            }
            return .{ .application_data = content };
        },
        .handshake => {
            if (content.len == 0) return error.UnexpectedMessage;
            var respond = false;
            var saw_key_update = false;
            var nst_event: ?NewSessionTicket = null;
            var hr: HandshakeReader = .init(content);
            while (try hr.next()) |msg| {
                switch (msg.type) {
                    .key_update => {
                        self.post_handshake_key_update_count +|= 1;
                        if (self.post_handshake_key_update_count >
                            max_post_handshake_key_updates)
                        {
                            return error.TooManyKeyUpdates;
                        }
                        // RFC 8446 §5.1: a message immediately preceding a key
                        // change MUST align with a record boundary. A KeyUpdate
                        // sharing its record with anything that follows would be
                        // protected under a different key epoch than it implies.
                        // Reject before ratcheting (cf. Go CVE-2026-32283).
                        if (hr.r.remaining().len != 0) return error.UnexpectedMessage;
                        if (try handshake.parseKeyUpdate(msg.raw) == .update_requested) {
                            respond = true;
                        }
                        // Ratchet the receive key only after consuming the
                        // KeyUpdate (RFC 8446 §4.6.3).
                        const next_rx = try self.suite.ratchetServerKey();
                        self.rx.deinit();
                        self.rx = next_rx;
                        saw_key_update = true;
                    },
                    .new_session_ticket => {
                        self.post_handshake_new_session_ticket_count +|= 1;
                        if (self.post_handshake_new_session_ticket_count >
                            max_post_handshake_new_session_tickets)
                        {
                            return error.TooManyNewSessionTickets;
                        }
                        // Parse and surface to the caller; the caller calls
                        // deriveSessionTicket to store resumption material.
                        // RFC 8446 §4.6.1. If multiple tickets are coalesced in
                        // one record, the last one is surfaced.
                        nst_event = try NewSessionTicket.parse(msg.raw);
                    },
                    else => return error.UnexpectedMessage,
                }
            }
            // A KeyUpdate must be last in its record (§5.1). A preceding
            // NewSessionTicket is therefore secondary to the epoch change.
            if (saw_key_update) {
                if (respond) self.key_update_obligation = .response_owed;
                return .{ .key_update = if (respond)
                    .update_requested
                else
                    .update_not_requested };
            }
            if (nst_event) |nst| return .{ .new_session_ticket = nst };
            return .none;
        },
        .alert => {
            const a = try alert.parse(content);
            if (a.isCloseNotify()) return .closed;
            self.last_peer_alert = a;
            return error.PeerAlert;
        },
        else => return error.UnexpectedRecord,
    }
}

fn handleConnected(
    self: *ClientHandshake,
    record: []u8,
    out: []u8,
) (ReceiveError || SendError)!Event {
    return switch (try self.receiveRecord(record)) {
        .application_data => |data| .{ .application_data = data },
        .key_update => |request| if (request == .update_requested) blk: {
            const response = try self.sendKeyUpdate(out, .update_not_requested);
            break :blk .{ .key_update = .{ .response = response, .rx = true, .tx = true } };
        } else .{ .key_update = .{ .response = null, .rx = true, .tx = false } },
        .new_session_ticket => |ticket| .{ .new_session_ticket = ticket },
        .none => .none,
        .closed => .closed,
    };
}

/// Send a KeyUpdate. Encrypts the message under the current (old) send key,
/// then ratchets our send key so subsequent records use the next generation
/// (RFC 8446 §4.6.3, §7.2). `request` asks the peer to update in return.
pub fn sendKeyUpdate(
    self: *ClientHandshake,
    out: []u8,
    request: KeyUpdateRequest,
) SendError![]const u8 {
    return handshake.sendKeyUpdate(.client, self, out, request);
}

/// Advance client TX after Linux kTLS has accepted a KeyUpdate control record
/// under the old key. `request` must match that record; a not-requested update
/// satisfies any owed response. Install `txKtlsInfo()` before any later send.
pub fn ratchetKtlsTx(
    self: *ClientHandshake,
    request: KeyUpdateRequest,
) SendError!void {
    return handshake.ratchetKtlsTx(.client, self, request);
}

// RFC 8448 §3 raw handshake messages (4-byte handshake header included, no
// record framing), shared across the transcript and key-schedule tests.
const rfc8448_client_hello = [_]u8{
    0x01, 0x00, 0x00, 0xc0, 0x03, 0x03, 0xcb, 0x34,
    0xec, 0xb1, 0xe7, 0x81, 0x63, 0xba, 0x1c, 0x38,
    0xc6, 0xda, 0xcb, 0x19, 0x6a, 0x6d, 0xff, 0xa2,
    0x1a, 0x8d, 0x99, 0x12, 0xec, 0x18, 0xa2, 0xef,
    0x62, 0x83, 0x02, 0x4d, 0xec, 0xe7, 0x00, 0x00,
    0x06, 0x13, 0x01, 0x13, 0x03, 0x13, 0x02, 0x01,
    0x00, 0x00, 0x91, 0x00, 0x00, 0x00, 0x0b, 0x00,
    0x09, 0x00, 0x00, 0x06, 0x73, 0x65, 0x72, 0x76,
    0x65, 0x72, 0xff, 0x01, 0x00, 0x01, 0x00, 0x00,
    0x0a, 0x00, 0x14, 0x00, 0x12, 0x00, 0x1d, 0x00,
    0x17, 0x00, 0x18, 0x00, 0x19, 0x01, 0x00, 0x01,
    0x01, 0x01, 0x02, 0x01, 0x03, 0x01, 0x04, 0x00,
    0x23, 0x00, 0x00, 0x00, 0x33, 0x00, 0x26, 0x00,
    0x24, 0x00, 0x1d, 0x00, 0x20, 0x99, 0x38, 0x1d,
    0xe5, 0x60, 0xe4, 0xbd, 0x43, 0xd2, 0x3d, 0x8e,
    0x43, 0x5a, 0x7d, 0xba, 0xfe, 0xb3, 0xc0, 0x6e,
    0x51, 0xc1, 0x3c, 0xae, 0x4d, 0x54, 0x13, 0x69,
    0x1e, 0x52, 0x9a, 0xaf, 0x2c, 0x00, 0x2b, 0x00,
    0x03, 0x02, 0x03, 0x04, 0x00, 0x0d, 0x00, 0x20,
    0x00, 0x1e, 0x04, 0x03, 0x05, 0x03, 0x06, 0x03,
    0x02, 0x03, 0x08, 0x04, 0x08, 0x05, 0x08, 0x06,
    0x04, 0x01, 0x05, 0x01, 0x06, 0x01, 0x02, 0x01,
    0x04, 0x02, 0x05, 0x02, 0x06, 0x02, 0x02, 0x02,
    0x00, 0x2d, 0x00, 0x02, 0x01, 0x01, 0x00, 0x1c,
    0x00, 0x02, 0x40, 0x01,
};

const rfc8448_server_hello = [_]u8{
    0x02, 0x00, 0x00, 0x56, 0x03, 0x03, 0xa6, 0xaf,
    0x06, 0xa4, 0x12, 0x18, 0x60, 0xdc, 0x5e, 0x6e,
    0x60, 0x24, 0x9c, 0xd3, 0x4c, 0x95, 0x93, 0x0c,
    0x8a, 0xc5, 0xcb, 0x14, 0x34, 0xda, 0xc1, 0x55,
    0x77, 0x2e, 0xd3, 0xe2, 0x69, 0x28, 0x00, 0x13,
    0x01, 0x00, 0x00, 0x2e, 0x00, 0x33, 0x00, 0x24,
    0x00, 0x1d, 0x00, 0x20, 0xc9, 0x82, 0x88, 0x76,
    0x11, 0x20, 0x95, 0xfe, 0x66, 0x76, 0x2b, 0xdb,
    0xf7, 0xc6, 0x72, 0xe1, 0x56, 0xd6, 0xcc, 0x25,
    0x3b, 0x83, 0x3d, 0xf1, 0xdd, 0x69, 0xb1, 0xb0,
    0x4e, 0x75, 0x1f, 0x0f, 0x00, 0x2b, 0x00, 0x02,
    0x03, 0x04,
};

// RFC 8446 §4.4.1 — Transcript-Hash over handshake messages.
// Vector from RFC 8448 §3 (simple 1-RTT handshake, TLS_AES_128_GCM_SHA256):
// SHA-256(ClientHello || ServerHello) =
//   860c06edc07858ee8e78f0e7428c58edd6b43f2ca3e6e95f02ed063cf0e1cad8
test "transcript hash: RFC 8448 §3 ClientHello || ServerHello" {
    var hs: ClientHandshake = .init(try testConfig(.{ .secret_key = .zero, .public_key = .zero }));
    defer hs.deinit();
    hs.suite.update(&rfc8448_client_hello);
    hs.suite.update(&rfc8448_server_hello);

    // Still buffering (no ServerHello processed); check the SHA-256 candidate.
    const th = hs.suite.buffering.sha256.peek();
    try testing.expectEqualSlices(u8, &.{
        0x86, 0x0c, 0x06, 0xed, 0xc0, 0x78, 0x58, 0xee,
        0x8e, 0x78, 0xf0, 0xe7, 0x42, 0x8c, 0x58, 0xed,
        0xd6, 0xb4, 0x3f, 0x2c, 0xa3, 0xe6, 0xe9, 0x5f,
        0x02, 0xed, 0x06, 0x3c, 0xf0, 0xe1, 0xca, 0xd8,
    }, &th);
}

// RFC 8446 §7.1 — handshake key schedule driven by the live transcript.
// Vectors from RFC 8448 §3. The DHE shared secret and the resulting server
// handshake write_key / write_iv and server finished_key are ground truth.
test "deriveHandshakeKeys: RFC 8448 §3 server handshake key/iv/finished" {
    const dhe = [_]u8{
        0x8b, 0xd4, 0x05, 0x4f, 0xb5, 0x5b, 0x9d, 0x63,
        0xfd, 0xfb, 0xac, 0xf9, 0xf0, 0x4b, 0x9f, 0x0d,
        0x35, 0xe6, 0xd6, 0x3f, 0x53, 0x75, 0x63, 0xef,
        0xd4, 0x62, 0x72, 0x90, 0x0f, 0x89, 0x49, 0x2d,
    };

    var hs: ClientHandshake = .init(try testConfig(.{ .secret_key = .zero, .public_key = .zero }));
    defer hs.deinit();
    hs.suite.update(&rfc8448_client_hello);
    hs.suite.update(&rfc8448_server_hello);
    // Collapse to the SHA-256 arm (as processServerHello would for this suite).
    const b = hs.suite.buffering;
    hs.suite = .{ .sha256 = HashArm(hkdf.HkdfSha256, Sha256).init(b.sha256, .aes_128_gcm_sha256) };

    var keys = try deriveHandshakeKeys(&hs.suite, &dhe, null, null);
    defer keys.rx.deinit();
    defer keys.tx.deinit();

    // server_write_key
    try testing.expectEqualSlices(u8, &.{
        0x3f, 0xce, 0x51, 0x60, 0x09, 0xc2, 0x17, 0x27,
        0xd0, 0xf2, 0xe4, 0xe8, 0x6e, 0xe4, 0x03, 0xbc,
    }, &keys.rx.aead.aes_128_gcm_sha256.data);
    // server_write_iv
    try testing.expectEqualSlices(u8, &.{
        0x5d, 0x31, 0x3e, 0xb2, 0x67, 0x12, 0x76, 0xee,
        0x13, 0x00, 0x0b, 0x30,
    }, &keys.rx.iv.data);
    // server finished_key (retained in the arm)
    try testing.expectEqualSlices(u8, &.{
        0x00, 0x8d, 0x3b, 0x66, 0xf8, 0x16, 0xea, 0x55,
        0x9f, 0x96, 0xb5, 0x37, 0xe8, 0x85, 0xc3, 0x1f,
        0xc0, 0x68, 0xbf, 0x49, 0x2c, 0x65, 0x2f, 0x01,
        0xf2, 0x88, 0xa1, 0xd8, 0xcd, 0xc1, 0x9f, 0xc8,
    }, &hs.suite.sha256.server_finished_key.data);
}

// RFC 8448 §3 client ephemeral X25519 keypair (secret + the public from the
// ClientHello key_share).
fn testConfig(keypair: x25519.KeyPair) !Config {
    return .{ .keypairs = try .init(keypair), .host_name = null, .now_sec = 0, .random = .zero };
}

const p256_client_seed: p256.SecretKey = .init(.{
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
    0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
    0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
    0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f,
});

const p256_server_seed: p256.SecretKey = .init(.{
    0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27,
    0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f,
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
    0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f,
});

const rfc8448_client_keypair: x25519.KeyPair = .{
    .secret_key = .init(.{
        0x49, 0xaf, 0x42, 0xba, 0x7f, 0x79, 0x94, 0x85,
        0x2d, 0x71, 0x3e, 0xf2, 0x78, 0x4b, 0xcb, 0xca,
        0xa7, 0x91, 0x1d, 0xe2, 0x6a, 0xdc, 0x56, 0x42,
        0xcb, 0x63, 0x45, 0x40, 0xe7, 0xea, 0x50, 0x05,
    }),
    .public_key = .init(.{
        0x99, 0x38, 0x1d, 0xe5, 0x60, 0xe4, 0xbd, 0x43,
        0xd2, 0x3d, 0x8e, 0x43, 0x5a, 0x7d, 0xba, 0xfe,
        0xb3, 0xc0, 0x6e, 0x51, 0xc1, 0x3c, 0xae, 0x4d,
        0x54, 0x13, 0x69, 0x1e, 0x52, 0x9a, 0xaf, 0x2c,
    }),
};

// RFC 8446 §4.1.3, §7.1 — ServerHello processing end to end: parse, absorb,
// X25519 DHE, key schedule. The installed rx RecordLayer must carry the
// RFC 8448 §3 server handshake write key, proving the X25519 + key-schedule
// integration (not just isolated derivation from a literal shared secret).
test "processServerHello: RFC 8448 §3 installs server handshake keys" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    try hs.processServerHello(&rfc8448_server_hello);

    try testing.expectEqual(.wait_ee, hs.state);
    try testing.expectEqualSlices(u8, &.{
        0x3f, 0xce, 0x51, 0x60, 0x09, 0xc2, 0x17, 0x27,
        0xd0, 0xf2, 0xe4, 0xe8, 0x6e, 0xe4, 0x03, 0xbc,
    }, &hs.rx.aead.aes_128_gcm_sha256.data);
}

// RFC 8446 §4.2.8.2, §7.4.2 — the client accepts a secp256r1 ServerHello
// key_share it offered in ClientHello and derives handshake traffic keys.
test "processServerHello: accepts secp256r1 key_share" {
    const client_p256 = try p256.KeyPair.generateDeterministic(p256_client_seed);
    const server_p256 = try p256.KeyPair.generateDeterministic(p256_server_seed);
    var hs: ClientHandshake = .init(.{
        .keypairs = .initWithP256(rfc8448_client_keypair, client_p256),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = hs.keypairs.x25519.public_key,
        .public_key_p256 = hs.keypairs.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    hs.injectClientHello(ch);

    var sh_buf: [192]u8 = undefined;
    // The client offered P-256, so the ServerHello answers with it.
    var server_ks: server_hello.KeyShare = .{ .secp256r1 = server_p256.public_key };
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
    );
    try hs.processServerHello(sh);
    try testing.expectEqual(.wait_ee, hs.state);
}

// RFC 8446 §4.2.8.2, §6.2 — malformed P-256 key_exchange is illegal_parameter.
test "processServerHello: rejects invalid secp256r1 point" {
    const client_p256 = try p256.KeyPair.generateDeterministic(p256_client_seed);
    var bad_p256: p256.PublicKey = .init(@splat(0));
    bad_p256.data[0] = 0x04;
    var hs: ClientHandshake = .init(.{
        .keypairs = .initWithP256(rfc8448_client_keypair, client_p256),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = hs.keypairs.x25519.public_key,
        .public_key_p256 = hs.keypairs.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    hs.injectClientHello(ch);

    var sh_buf: [192]u8 = undefined;
    const bad_ks: server_hello.KeyShare = .{ .secp256r1 = bad_p256 };
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &bad_ks,
    );
    try testing.expectError(error.IdentityElement, hs.processServerHello(sh));
    try testing.expectEqual(.illegal_parameter, alert.alertForError(error.IdentityElement).?);
}

// RFC 8446 §4.1.3 — ServerHello key_share must select an offered group.
test "processServerHello: rejects unoffered secp256r1 key_share" {
    const server_p256 = try p256.KeyPair.generateDeterministic(p256_server_seed);
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, hs.keypairs.x25519.public_key);
    hs.injectClientHello(ch);

    var sh_buf: [192]u8 = undefined;
    // A group the client did not offer: X25519 in an approved-only build,
    // P-256 in the default one.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    var server_ks: server_hello.KeyShare = if (offers_x25519)
        .{ .secp256r1 = server_p256.public_key }
    else
        .{ .x25519 = x25519.PublicKey.init(@splat(0x11)) };
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
    );
    try testing.expectError(error.UnsupportedKeyShareGroup, hs.processServerHello(sh));
}

// RFC 8446 §4.1.3 — ServerHello legacy_session_id_echo must match ClientHello.
test "processServerHello: rejects mismatched session id echo" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var sh_buf: [128]u8 = undefined;
    const sh = try server_hello.encode(
        &sh_buf,
        @splat(0xab),
        &.{0x01},
        .aes_128_gcm_sha256,
        .zero,
    );
    try testing.expectError(error.InvalidSessionIdEcho, hs.processServerHello(sh));
}

// RFC 8446 §4.2.8 — TLS 1.3 DHE negotiation requires a ServerHello key_share.
test "processServerHello: rejects a missing key_share after TLS 1.3 selection" {
    const message = "\x02\x00\x00\x2e\x03\x03" ++ @as([32]u8, @splat(0xab)) ++
        "\x00\x13\x01\x00\x00\x06\x00\x2b\x00\x02\x03\x04";
    var parsed: server_hello.ServerHello = undefined;
    try testing.expectError(
        error.MissingExtension,
        server_hello.parseWithSessionIdEcho(message, &.{}, &parsed),
    );
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    const failure: ServerHelloError = if (hs.processServerHello(message)) |_|
        return error.TestExpectedError
    else |err|
        err;
    try testing.expectEqual(error.MissingExtension, failure);
    try testing.expectEqual(.wait_sh, hs.state);
    var out: [64]u8 = undefined;
    const response = try hs.sendAlert(alert.alertForError(failure).?, &out);
    try expectPlaintextAlert(response, .missing_extension);
}

// RFC 8446 §4.1.3 — ServerHello must select a cipher suite offered by ClientHello.
test "processServerHello: rejects unoffered cipher suite" {
    var hs: ClientHandshake = .init(try testConfig(.generate()));
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, hs.keypairs.x25519.public_key);
    // Keep TLS_AES_128_GCM_SHA256 and replace the other recognized suites with unknowns.
    ch_buf[43..47].* = .{ 0x12, 0x34, 0x56, 0x78 };
    hs.injectClientHello(ch);

    var sh_buf: [128]u8 = undefined;
    const sh = try server_hello.encode(&sh_buf, @splat(0xab), &.{}, .aes_256_gcm_sha384, .zero);
    try testing.expectError(error.UnsupportedCipherSuite, hs.processServerHello(sh));

    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.illegal_parameter, &out);
    try expectPlaintextAlert(rec, .illegal_parameter);
}

// RFC 8448 §3 vectors, base64-encoded inside a txtar archive (decoded at test
// time): server_flight.b64 = EE||Cert||CV||Finished plaintext;
// server_flight_record.b64 = the same flight as an encrypted wire record.
//
// The fixture imports live inside the function so the public tls module
// never requires the fixtures module (which is test-only and not included
// in the published tarball). Issue #66.

// Decode a base64 entry from the embedded RFC 8448 archive into `out`.
// Test-only — the fixtures import lives inside the function so the public tls
// module never requires the fixtures module (test-only, not in the published
// tarball). Issue #66.
fn rfc8448Fixture(comptime name: []const u8, out: []u8) []u8 {
    // ziglint-ignore: Z028 -- test-only import; the published tls module
    // must not require the fixtures module (#66).
    const bytes = @import("fixtures").rfc8448.b64(name);
    @memcpy(out[0..bytes.len], bytes);
    return out[0..bytes.len];
}

fn serverEcdsaCertDerForTest() []const u8 {
    // ziglint-ignore: Z028, Z007
    return &@import("fixtures").server_ecdsa_cert_der;
}

fn flightReadyClient() !ClientHandshake {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    errdefer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    return hs;
}

fn expectEncryptedAlert(
    peer: *RecordLayer,
    record: []const u8,
    description: alert.Description,
) !void {
    var buf: [128]u8 = undefined;
    @memcpy(buf[0..record.len], record);
    const dec = try peer.decrypt(buf[0..record.len]);
    try testing.expectEqual(frame.ContentType.alert, dec.content_type);
    const a = try alert.parse(dec.content);
    try testing.expectEqual(alert.Level.fatal, a.level);
    try testing.expectEqual(description, a.description);
}

fn expectPlaintextAlert(record: []const u8, description: alert.Description) !void {
    const hdr = try frame.parseHeader(record);
    try testing.expectEqual(frame.ContentType.alert, hdr.content_type);
    try testing.expectEqual(@as(u16, 2), hdr.length());
    const a = try alert.parse(record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqual(alert.Level.fatal, a.level);
    try testing.expectEqual(description, a.description);
}

fn incrementU24(field: *[3]u8, n: u24) void {
    const value: u24 = (@as(u24, field[0]) << 16) |
        (@as(u24, field[1]) << 8) |
        field[2];
    const updated = value + n;
    field[0] = @intCast(updated >> 16);
    field[1] = @intCast((updated >> 8) & 0xff);
    field[2] = @intCast(updated & 0xff);
}

fn appendLeafCertificateExtensions(msg: []u8, msg_len: usize, extensions: []const u8) []const u8 {
    const ext_len_pos = msg_len - 2;
    @memcpy(msg[msg_len..][0..extensions.len], extensions);
    const ext_len: u16 = @intCast(extensions.len);
    msg[ext_len_pos..][0..2].* = .{ @intCast(ext_len >> 8), @intCast(ext_len & 0xff) };
    incrementU24(msg[1..4], @intCast(extensions.len));
    incrementU24(msg[5..8], @intCast(extensions.len));
    return msg[0 .. msg_len + extensions.len];
}

fn encryptAllZeroInnerForTest(tx: *RecordLayer, inner_len: usize, out: []u8) ![]u8 {
    const total = frame.header_len + inner_len + aead.tag_len;
    const header: frame.Header = .init(.application_data, @intCast(inner_len + aead.tag_len));
    out[0..frame.header_len].* = mem.toBytes(header);
    const inner = out[frame.header_len..][0..inner_len];
    @memset(inner, 0);
    var tag: aead.Tag = undefined;
    const npub = aead.construct(&tx.iv, tx.seq);
    try tx.aead.encrypt(&tx.ctx, inner, &tag, inner, out[0..frame.header_len], &npub);
    out[frame.header_len + inner_len ..][0..aead.tag_len].* = tag.data;
    tx.seq += 1;
    return out[0..total];
}

// RFC 8446 §4.3-§4.4 — the full encrypted flight driven by the live transcript.
// One call exercises EncryptedExtensions parsing, RSA-PSS CertificateVerify
// over the through-Certificate transcript, and the server Finished MAC over the
// through-CertificateVerify transcript — all against genuine RFC 8448 §3 bytes.
// RFC 8448 uses self-contained test certificates; tests that drive the full
// Certificate message opt into signature-only chain handling explicitly.
test "processFlight: stores selected ALPN" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.offerAlpn(&.{ "h2", "http/1.1" });
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    const ee = [_]u8{
        0x08, 0x00, 0x00, 0x0b,
        0x00, 0x09, 0x00, 0x10,
        0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',
    };
    try hs.processFlight(&ee, hs.policy);
    try testing.expectEqualStrings("h2", hs.selectedAlpnProtocol().?);
    try testing.expectEqual(.wait_cert_or_cr, hs.state);
}

test "processFlight: rejects unoffered ALPN" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.offerAlpn(&.{"http/1.1"});
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    const ee = [_]u8{
        0x08, 0x00, 0x00, 0x0b,
        0x00, 0x09, 0x00, 0x10,
        0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',
    };
    try testing.expectError(error.UnofferedAlpnProtocol, hs.processFlight(&ee, hs.policy));
}

test "processFlight: rejects unanchored Certificate by default" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    try testing.expectError(
        error.MissingTrustAnchor,
        hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy),
    );
    try testing.expectEqual(.wait_cert_or_cr, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(alert.alertForError(error.MissingTrustAnchor).?, &out);
    try expectEncryptedAlert(&peer, rec, .unknown_ca);
}

// RFC 8446 §4.4.2 — server Certificate request_context is always empty.
test "processFlight: rejects non-empty server Certificate request context" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);
    const cert = (try hr.next()).?;

    var bad_cert: [2048]u8 = undefined;
    @memcpy(bad_cert[0..cert.raw.len], cert.raw);
    @memmove(bad_cert[6 .. cert.raw.len + 1], bad_cert[5..cert.raw.len]);
    bad_cert[4] = 1;
    bad_cert[5] = 0xaa;
    incrementU24(bad_cert[1..4], 1);

    try testing.expectError(
        error.UnexpectedCertificateRequestContext,
        hs.processFlight(bad_cert[0 .. cert.raw.len + 1], hs.policy),
    );
    try testing.expectEqual(.wait_cert_or_cr, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.illegal_parameter, &out);
    try expectEncryptedAlert(&peer, rec, .illegal_parameter);
}

// RFC 8446 §4.4.2.4 — an empty server Certificate maps to decode_error.
test "processFlight: rejects empty server Certificate list" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);

    const empty_cert = [_]u8{
        @backingInt(HandshakeType.certificate), 0x00, 0x00, 0x04,
        0x00,                                   0x00, 0x00, 0x00,
    };
    try testing.expectError(error.EmptyCertificateList, hs.processFlight(&empty_cert, hs.policy));
    try testing.expectEqual(.wait_cert_or_cr, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.decode_error, &out);
    try expectEncryptedAlert(&peer, rec, .decode_error);
}

// RFC 8446 §4.2 — extension responses not offered in ClientHello abort with
// unsupported_extension.
test "processFlight: rejects unsolicited EncryptedExtensions ALPN" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    const bad_ee = [_]u8{
        @backingInt(HandshakeType.encrypted_extensions), 0x00, 0x00, 0x0b,
        0x00,                                            0x09, 0x00, 0x10,
        0x00,                                            0x05, 0x00, 0x03,
        0x02,                                            'h',  '2',
    };
    try testing.expectError(error.UnsupportedExtension, hs.processFlight(&bad_ee, hs.policy));
    try testing.expectEqual(.wait_ee, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(alert.alertForError(error.UnsupportedExtension).?, &out);
    try expectEncryptedAlert(&peer, rec, .unsupported_extension);
}

// RFC 8446 §4.4.2.1 — unrequested CertificateEntry response extensions are
// unsupported_extension failures for the current client policy.
test "processFlight: rejects unrequested server CertificateEntry status_request" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);
    const cert = (try hr.next()).?;

    var bad_cert: [2048]u8 = undefined;
    @memcpy(bad_cert[0..cert.raw.len], cert.raw);
    const ext = [_]u8{ 0x00, 0x05, 0x00, 0x00 };
    const with_ext = appendLeafCertificateExtensions(&bad_cert, cert.raw.len, &ext);

    try testing.expectError(error.UnsupportedExtension, hs.processFlight(with_ext, hs.policy));
    try testing.expectEqual(.wait_cert_or_cr, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.unsupported_extension, &out);
    try expectEncryptedAlert(&peer, rec, .unsupported_extension);
}

// RFC 8446 §4.4.2.2 — an unsupported certificate key fails before CertificateVerify.
test "handleRecord: rejects a server key above retention capacity" {
    const fixtures = @import("fixtures");
    var bundle: crypto.Certificate.Bundle = .{ .map = .empty, .bytes = .empty };
    defer bundle.deinit(testing.allocator);
    try bundle.bytes.appendSlice(testing.allocator, &fixtures.key_capacity_root_der);
    try bundle.parseCert(testing.allocator, 0, fixtures.key_capacity_time);
    var hs = try flightReadyClient();
    defer hs.deinit();
    hs.policy = .init;
    hs.policy.bundle = &bundle;
    hs.policy.host_name = "capacity.test";
    hs.policy.now_sec = fixtures.key_capacity_time;
    try hs.processFlight("\x08\x00\x00\x02\x00\x00", hs.policy);
    var plain: [4096]u8 = undefined;
    const cert = try certificate.encode(&plain, &.{}, &.{
        &fixtures.key_capacity_leaf_der,
        &fixtures.key_capacity_root_der,
    });
    const public_key = try certificate.parse(cert, hs.policy);
    try testing.expect(public_key.len > max_leaf_pub_key);
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    var record: [4096]u8 = undefined;
    const encrypted = try server_tx.encrypt(.handshake, cert, &record);
    var out: [128]u8 = undefined;
    const result = hs.handleRecord(record[0..encrypted.len], &out);
    const failure: HandleError = if (result) |_| return error.TestExpectedError else |err| err;
    try testing.expectEqual(error.CertificateKeyTooLarge, failure);
    var peer = try hs.tx.clone();
    defer peer.deinit();
    const response = try hs.sendAlert(alert.alertForError(failure).?, &out);
    try expectEncryptedAlert(&peer, response, .unsupported_certificate);
}

test "processFlight: RFC 8448 §3 full server flight to connected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy);
    try testing.expectEqual(.send_finished, hs.state);
    try testing.expectEqual(.finished_verified, hs.server_flight_progress);
}

// RFC 8446 §4.4 — Finished is the final message in the server authentication
// block; trailing handshake bytes in the same record are unexpected.
test "processFlight: rejects handshake message after server Finished" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight.b64", &flight_buf);
    const extra = [_]u8{ @backingInt(HandshakeType.finished), 0x00, 0x00, 0x00 };
    @memcpy(flight_buf[flight.len..][0..extra.len], &extra);

    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(flight_buf[0 .. flight.len + extra.len], hs.policy),
    );
}

// openssl s_server sends each flight message in its own record, so processFlight
// is called once per message with state persisting across calls. The leaf
// public key extracted at Certificate must survive to CertificateVerify.
test "processFlight: handshake message spanning records needs buffer" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight.b64", &flight_buf);
    try testing.expectError(error.UnexpectedEof, hs.processFlight(flight[0..2], hs.policy));
}

// RFC 8446 §5.1 — handshake messages MAY be split across records. Caller-owned
// reassembly storage keeps tls allocation-free while supporting large flights.
test "processFlight: reassembles handshake message split across records" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight.b64", &flight_buf);
    try hs.processFlight(flight[0..2], hs.policy);
    try testing.expectEqual(@as(usize, 2), hs.handshake_buf.len);
    try hs.processFlight(flight[2..], hs.policy);
    try testing.expectEqual(@as(usize, 0), hs.handshake_buf.len);
    try testing.expectEqual(.send_finished, hs.state);
}

// RFC 8446 §4.4, §5.1 — reassembly must not discard a handshake message
// coalesced after the server Finished in the completed record payload.
test "processFlight: buffered path rejects handshake message after server Finished" {
    var hs = try flightReadyClient();
    defer hs.deinit();
    var reassembly: [2048]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);

    var flight_buf: [2048]u8 = undefined;
    const flight = rfc8448Fixture("server_flight.b64", &flight_buf);
    const extra = [_]u8{ @backingInt(HandshakeType.finished), 0x00, 0x00, 0x00 };
    @memcpy(flight_buf[flight.len..][0..extra.len], &extra);

    try hs.processFlight(flight_buf[0..2], hs.policy);
    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(flight_buf[2 .. flight.len + extra.len], hs.policy),
    );
}

test "processFlight: RFC 8448 §3 flight split one message per record" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    while (try hr.next()) |msg| {
        try hs.processFlight(msg.raw, hs.policy);
    }
    try testing.expectEqual(.send_finished, hs.state);
}

// RFC 8446 §4.1.3 — a malformed ServerHello is a decode_error failure.
test "handleRecord: malformed ServerHello is rejected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var sh_record = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x04 } ++ rfc8448_server_hello[0..4].*;
    var out: [64]u8 = undefined;
    try testing.expectError(error.InvalidHandshakeLength, hs.handleRecord(&sh_record, &out));
    try testing.expectEqual(.wait_sh, hs.state);

    const rec = try hs.sendAlert(.decode_error, &out);
    try expectPlaintextAlert(rec, .decode_error);
}

// RFC 8446 §4 — EncryptedExtensions is the first encrypted server flight
// message; Finished in wait_ee is an unexpected_message failure.
test "processFlight: rejects Finished before EncryptedExtensions" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    const bad_finished: [4 + 32]u8 = .{
        @backingInt(HandshakeType.finished), 0x00, 0x00, 0x20,
    } ++ @as([32]u8, @splat(0xaa));
    try testing.expectError(error.UnexpectedMessage, hs.processFlight(&bad_finished, hs.policy));
    try testing.expectEqual(.wait_ee, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, rec, .unexpected_message);
}

// RFC 8446 §4.4.3 — CertificateVerify must appear after Certificate.
test "processFlight: rejects CertificateVerify before Certificate" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);
    _ = (try hr.next()).?; // Certificate
    const cv = (try hr.next()).?;

    try testing.expectError(error.UnexpectedMessage, hs.processFlight(cv.raw, hs.policy));
    try testing.expectEqual(.wait_cert_or_cr, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, rec, .unexpected_message);
}

// RFC 8446 §4.4.3 — Finished must not appear before CertificateVerify.
test "processFlight: rejects Finished before CertificateVerify" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);
    const cert = (try hr.next()).?;
    try hs.processFlight(cert.raw, hs.policy);
    _ = (try hr.next()).?; // CertificateVerify
    const fin = (try hr.next()).?;

    try testing.expectError(error.UnexpectedMessage, hs.processFlight(fin.raw, hs.policy));
    try testing.expectEqual(.wait_cv, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, rec, .unexpected_message);
}

// RFC 8446 §4.2.3, §4.4.2.2 — client chain verification enforces the effective
// certificate-signature offer from ClientHello (signature_algorithms_cert when
// present, else signature_algorithms). Uses an ECDSA P-256 certificate so the
// rejection comes from the client's offer rather than backend capabilities on
// every backend, including native.
test "processFlight: rejects server certificate excluded by signature_algorithms_cert" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;

    // Append signature_algorithms_cert=[ecdsa_secp384r1_sha384] to the RFC 8448
    // ClientHello so ecdsa_secp256r1_sha256 is excluded for certificates while
    // remaining in every backend's capability table.
    const cert_ext = [_]u8{ 0x00, 0x32, 0x00, 0x04, 0x00, 0x02, 0x05, 0x03 };
    var ch_buf: [rfc8448_client_hello.len + cert_ext.len]u8 = undefined;
    @memcpy(ch_buf[0..rfc8448_client_hello.len], &rfc8448_client_hello);
    @memcpy(ch_buf[rfc8448_client_hello.len..], &cert_ext);
    const body_len: u24 = @intCast(ch_buf.len - 4);
    ch_buf[1] = @truncate(body_len >> 16);
    ch_buf[2] = @truncate(body_len >> 8);
    ch_buf[3] = @truncate(body_len);
    const exts_len_off: usize = 49;
    const old_exts_len = memx.readInt(u16, ch_buf[exts_len_off..][0..2]);
    memx.writeInt(
        u16,
        ch_buf[exts_len_off..][0..2],
        old_exts_len + @as(u16, @intCast(cert_ext.len)),
    );

    hs.injectClientHello(&ch_buf);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);

    var ecdsa_cert_buf: [1024]u8 = undefined;
    const ecdsa_cert_msg = try certificate.encode(
        &ecdsa_cert_buf,
        &.{},
        &.{serverEcdsaCertDerForTest()},
    );
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        hs.processFlight(ecdsa_cert_msg, hs.policy),
    );
    try testing.expectEqual(
        alert.Description.unsupported_certificate,
        alert.alertForError(error.CertificateSignatureAlgorithmRejected).?,
    );

    // Control: permitting ecdsa_secp256r1_sha256 in signature_algorithms_cert
    // accepts the same ECDSA P-256 certificate.
    var allowed_ch = ch_buf;
    allowed_ch[allowed_ch.len - 2] = 0x04;
    allowed_ch[allowed_ch.len - 1] = 0x03;
    var ok_hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer ok_hs.deinit();
    ok_hs.policy.insecure_no_chain_anchor = true;
    ok_hs.injectClientHello(&allowed_ch);
    try ok_hs.processServerHello(&rfc8448_server_hello);
    try ok_hs.processFlight(ee.raw, ok_hs.policy);
    try ok_hs.processFlight(ecdsa_cert_msg, ok_hs.policy);
}

// RFC 8446 §4.2.3, §4.4.2.2 — when ClientHello omits signature_algorithms_cert,
// client verification falls back to signature_algorithms.
test "processFlight: omitted signature_algorithms_cert falls back to signature_algorithms" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;

    // RFC 8448 ClientHello omits signature_algorithms_cert. Overwrite its
    // signature_algorithms entries with ecdsa_secp384r1_sha384 only, excluding
    // the ECDSA P-256 certificate's ecdsa_secp256r1_sha256 signature.
    var ch_buf = rfc8448_client_hello;
    const sig_algs = @constCast(client_hello.extension(
        &ch_buf,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    var i: usize = 2;
    while (i < sig_algs.len) : (i += 2) {
        memx.writeInt(
            u16,
            sig_algs[i..][0..2],
            @backingInt(SignatureScheme.ecdsa_secp384r1_sha384),
        );
    }

    hs.injectClientHello(&ch_buf);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);

    var ecdsa_cert_buf: [1024]u8 = undefined;
    const ecdsa_cert_msg = try certificate.encode(
        &ecdsa_cert_buf,
        &.{},
        &.{serverEcdsaCertDerForTest()},
    );
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        hs.processFlight(ecdsa_cert_msg, hs.policy),
    );
}

// RFC 8446 §4.4.3 — CertificateVerify must use a SignatureScheme offered by
// the client in signature_algorithms.
test "processFlight: rejects unoffered CertificateVerify scheme" {
    var hs = try flightReadyClient();
    defer hs.deinit();
    hs.offered_signature_schemes.clear();
    try hs.offered_signature_schemes.append(.ecdsa_secp256r1_sha256);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);
    const cert = (try hr.next()).?;
    try hs.processFlight(cert.raw, hs.policy);
    const cv = (try hr.next()).?;

    try testing.expectError(error.UnsupportedSignatureScheme, hs.processFlight(cv.raw, hs.policy));
    try testing.expectEqual(.wait_cv, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const description = alert.alertForError(error.UnsupportedSignatureScheme).?;
    const rec = try hs.sendAlert(description, &out);
    try expectEncryptedAlert(&peer, rec, .illegal_parameter);
}

// RFC 8446 §4.4.3 — a bad CertificateVerify signature is a decrypt_error alert.
test "processFlight: rejects wrong CertificateVerify signature" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);
    const cert = (try hr.next()).?;
    try hs.processFlight(cert.raw, hs.policy);
    const cv = (try hr.next()).?;

    var bad_cv: [512]u8 = undefined;
    @memcpy(bad_cv[0..cv.raw.len], cv.raw);
    bad_cv[cv.raw.len - 1] ^= 0xff;
    try testing.expectError(
        error.SignatureVerificationFailed,
        hs.processFlight(bad_cv[0..cv.raw.len], hs.policy),
    );
    try testing.expectEqual(.wait_cv, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.decrypt_error, &out);
    try expectEncryptedAlert(&peer, rec, .decrypt_error);
}

// RFC 8446 §4.4.4 — a bad server Finished MAC is a decrypt_error alert.
test "processFlight: rejects wrong server Finished verify_data" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);
    const cert = (try hr.next()).?;
    try hs.processFlight(cert.raw, hs.policy);
    const cv = (try hr.next()).?;
    try hs.processFlight(cv.raw, hs.policy);
    const fin = (try hr.next()).?;

    var bad_fin: [64]u8 = undefined;
    @memcpy(bad_fin[0..fin.raw.len], fin.raw);
    bad_fin[4] ^= 0xff;
    try testing.expectError(
        error.InvalidVerifyData,
        hs.processFlight(bad_fin[0..fin.raw.len], hs.policy),
    );
    try testing.expectEqual(.wait_finished, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.decrypt_error, &out);
    try expectEncryptedAlert(&peer, rec, .decrypt_error);
}

// RFC 8446 §6 — a fatal plaintext alert during wait_sh aborts the handshake
// and records the peer's exact level/description for lastPeerAlert (#85).
test "handleRecord: plaintext fatal alert in wait_sh" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try testing.expect(hs.lastPeerAlert() == null);

    var alert_record = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.PeerAlert, hs.handleRecord(&alert_record, &out));
    try testing.expectEqual(.wait_sh, hs.state);
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        hs.lastPeerAlert(),
    );

    // Deinit + reinitialization of the same engine starts null (#85).
    hs.deinit();
    hs = .init(try testConfig(rfc8448_client_keypair));
    try testing.expect(hs.lastPeerAlert() == null);
}

// RFC 8446 §6 — Alert messages are exactly two bytes. A malformed alert
// record is a parse error, not a peer alert: it must not invent or replace
// the stored lastPeerAlert (#85).
test "handleRecord: malformed alert record does not set or replace lastPeerAlert" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    // 3-byte alert body: rejected by alert.parse as InvalidAlertLength.
    var bad = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x03, 0x02, 0x0a, 0x00 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.InvalidAlertLength, hs.handleRecord(&bad, &out));
    try testing.expect(hs.lastPeerAlert() == null);

    var fatal = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&fatal, &out));
    try testing.expectError(error.InvalidAlertLength, hs.handleRecord(&bad, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §6 — AlertLevel and AlertDescription are non-exhaustive; unknown
// codes are legal on the wire and must be preserved verbatim for diagnostics.
test "handleRecord: unknown alert codes are preserved" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var unknown = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x05, 0xee };
    var out: [64]u8 = undefined;
    try testing.expectError(error.PeerAlert, hs.handleRecord(&unknown, &out));
    try testing.expect(hs.lastPeerAlert() != null);
    const got = hs.lastPeerAlert().?;
    try testing.expectEqual(@as(u8, 5), @backingInt(got.level));
    try testing.expectEqual(@as(u8, 0xee), @backingInt(got.description));
}

// RFC 8446 §6 — a later non-close_notify alert replaces an earlier one;
// close_notify (§6.1) and malformed records leave the stored detail unchanged.
test "handleRecord: lastPeerAlert replaced by later alert, preserved by close/malformed" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    var out: [64]u8 = undefined;

    var first = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 }; // fatal handshake_failure
    try testing.expectError(error.PeerAlert, hs.handleRecord(&first, &out));
    // user_canceled is warning-level but not close_notify (§6.1).
    var second = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x5a };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&second, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .warning, .description = .user_canceled }),
        hs.lastPeerAlert(),
    );

    var close = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x00 };
    try testing.expectEqual(Event.none, try hs.handleRecord(&close, &out));
    var bad = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x03, 0x02, 0x28, 0x00 };
    try testing.expectError(error.InvalidAlertLength, hs.handleRecord(&bad, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .warning, .description = .user_canceled }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §D.4 — CCS before the first ClientHello is outside the compatibility window.
test "handleRecord: rejects ChangeCipherSpec before ClientHello" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §D.4 — a valid compatibility CCS is ignored after ClientHello and
// before the peer Finished.
test "handleRecord: drops valid ChangeCipherSpec after ClientHello" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    var out: [64]u8 = undefined;
    try testing.expectEqual(Event.none, try hs.handleRecord(&ccs, &out));
    try testing.expectEqual(.wait_sh, hs.state);
}

// RFC 8446 §D.4 — a compatibility CCS must carry exactly byte 0x01.
test "handleRecord: rejects malformed ChangeCipherSpec payload" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x02 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §6.2 — encrypted fatal alerts during the server flight abort.
test "handleRecord: encrypted fatal alert during server flight" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    const fatal = [_]u8{ 0x02, 0x28 }; // fatal, handshake_failure
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.alert, &fatal, &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.PeerAlert, hs.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.wait_ee, hs.state);
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §4.6.3 — KeyUpdate is post-handshake only.
test "handleRecord: rejects server KeyUpdate before Finished" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.handshake, &ku, &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, hs.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.wait_ee, hs.state);
}

// RFC 8446 §5 — a record length that exceeds the supplied bytes is incomplete.
test "handleRecord: truncated encrypted flight is rejected" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight_record.b64", &flight_buf);
    var out: [128]u8 = undefined;
    try testing.expectError(
        error.IncompleteRecord,
        hs.handleRecord(flight[0 .. flight.len - 1], &out),
    );
    try testing.expectEqual(.wait_ee, hs.state);
}

// RFC 8446 §5.2 — AEAD authentication failure maps to bad_record_mac.
test "handleRecord: corrupted encrypted flight is rejected" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight_record.b64", &flight_buf);
    flight[flight.len - 1] ^= 0xff;

    var out: [128]u8 = undefined;
    try testing.expectError(error.AuthenticationFailed, hs.handleRecord(flight, &out));
    try testing.expectEqual(.wait_ee, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    const rec = try hs.sendAlert(.bad_record_mac, &out);
    try expectEncryptedAlert(&peer, rec, .bad_record_mac);
}

// RFC 8446 §5.2 — unexpected inner content types are rejected after the handshake.
test "handleRecord: post-handshake unexpected inner content type is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.change_cipher_spec, "bad", &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.connected, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    const alert_rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, alert_rec, .unexpected_message);
}

// RFC 8446 §4.3 — application data is illegal before the handshake completes.
test "handleRecord: encrypted application data during server flight is rejected" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.application_data, "early", &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.wait_ee, hs.state);

    var peer = try hs.tx.clone();
    defer peer.deinit();
    const alert_rec = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, alert_rec, .unexpected_message);
}

// RFC 8448 §3 client Finished handshake message (verify_data over the
// transcript through the server Finished).
const rfc8448_client_finished = [_]u8{
    0x14, 0x00, 0x00, 0x20, 0xa8, 0xec, 0x43, 0x6d,
    0x67, 0x76, 0x34, 0xae, 0x52, 0x5a, 0xc1, 0xfc,
    0xeb, 0xe1, 0x1a, 0x03, 0x9e, 0xc1, 0x76, 0x94,
    0xfa, 0xc6, 0xe9, 0x85, 0x27, 0xb6, 0x42, 0xf2,
    0xed, 0xd5, 0xce, 0x61,
};

// A legal 0-RTT handshake must not be reported as a peer protocol error. The
// bare path does not implement early data yet; say so, and say it in a way
// that does not map to `unexpected_message`.
test "clientFinishedMessage: 0-RTT is unsupported, not unexpected_message" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy);

    // Simulate a server that accepted 0-RTT for an otherwise complete flight.
    hs.server_accepted_early_data = true;

    var out: [128]u8 = undefined;
    try testing.expectError(error.EarlyDataUnsupported, hs.clientFinishedMessage(&out));
    try testing.expectEqual(.internal, errors.classify(error.EarlyDataUnsupported));
    try testing.expectEqual(
        alert.Description.internal_error,
        alert.alertForError(error.EarlyDataUnsupported).?,
    );
}

// The bare-message entry must be the same state machine as the record entry:
// same plaintext flight, same key promotion, same terminal state.
test "clientFinishedMessage: bare flight equals what the record path encrypts" {
    var by_record: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer by_record.deinit();
    var by_message: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer by_message.deinit();
    inline for (.{ &by_record, &by_message }) |hs| {
        hs.policy.insecure_no_chain_anchor = true;
        hs.injectClientHello(&rfc8448_client_hello);
        try hs.processServerHello(&rfc8448_server_hello);
        var flight_buf: [1024]u8 = undefined;
        try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy);
    }

    // Mirror of the handshake-traffic encryptor at seq 0, captured before the
    // record path promotes the layers.
    var peer = try by_record.tx.clone();
    defer peer.deinit();

    var record_out: [128]u8 = undefined;
    const record = try by_record.clientFinished(&record_out);

    var message_out: [128]u8 = undefined;
    const message = try by_message.clientFinishedMessage(&message_out);

    var dec_buf: [128]u8 = undefined;
    @memcpy(dec_buf[0..record.len], record);
    const dec = try peer.decrypt(dec_buf[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, message, dec.content);
    try testing.expectEqualSlices(u8, &rfc8448_client_finished, message);

    try testing.expectEqual(.connected, by_record.state);
    try testing.expectEqual(.connected, by_message.state);
    try testing.expectEqual(by_record.cipherSuite(), by_message.cipherSuite());
}

// RFC 8446 §4.4.4, §7.1 — client Finished + application-key upgrade.
// Capture the client handshake-traffic layer before clientFinished swaps it,
// use it to decrypt the emitted record, and check the plaintext against the
// RFC 8448 §3 client Finished. Also check rx is now the §3 server application
// write key.
test "clientFinished: RFC 8448 §3 emits Finished and upgrades to app keys" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy);

    // Mirror of the encryptor: client handshake-traffic key at seq 0.
    var peer = try hs.tx.clone();
    defer peer.deinit();

    var out: [128]u8 = undefined;
    const record = try hs.clientFinished(&out);
    try testing.expectEqual(.connected, hs.state);

    var dec_buf: [128]u8 = undefined;
    @memcpy(dec_buf[0..record.len], record);
    const dec = try peer.decrypt(dec_buf[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &rfc8448_client_finished, dec.content);

    // rx is now the server application write key (RFC 8448 §3).
    try testing.expectEqualSlices(u8, &.{
        0x9f, 0x02, 0x28, 0x3b, 0x6c, 0x9c, 0x07, 0xef,
        0xc2, 0x6b, 0xb9, 0xf2, 0xac, 0x92, 0xe3, 0x56,
    }, &hs.rx.aead.aes_128_gcm_sha256.data);
}

// RFC 8446 §4.3.2 — CertificateRequest is allowed after EncryptedExtensions;
// with no client credentials configured, the client records the context so it
// can echo it in an empty Certificate before Finished.
test "processFlight: accepts CertificateRequest before server Certificate" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);
    try testing.expectEqual(.wait_cert_or_cr, hs.state);

    const schemes = [_]SignatureScheme{.ecdsa_secp256r1_sha256};
    var cr_buf: [64]u8 = undefined;
    const cr = try certificate_request.encode(&cr_buf, &schemes);
    try hs.processFlight(cr, hs.policy);

    try testing.expectEqual(.wait_cert, hs.state);
    try testing.expect(hs.received_certificate_request);
    try testing.expectEqualSlices(u8, &.{}, hs.certificate_request_context.constSlice());
}

// RFC 8446 §4.3.2 — handshake-time CertificateRequest request_context MUST be empty.
test "processFlight: rejects non-empty handshake CertificateRequest context" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);

    var flight_buf: [1024]u8 = undefined;
    var hr: HandshakeReader = .init(rfc8448Fixture("server_flight.b64", &flight_buf));
    const ee = (try hr.next()).?;
    try hs.processFlight(ee.raw, hs.policy);

    const cr = [_]u8{
        0x0d, 0x00, 0x00, 0x0c,
        0x01, 0xaa, 0x00, 0x08,
        0x00, 0x0d, 0x00, 0x04,
        0x00, 0x02, 0x04, 0x03,
    };
    try testing.expectError(
        error.UnexpectedCertificateRequestContext,
        hs.processFlight(&cr, hs.policy),
    );
    try testing.expectEqual(.wait_cert_or_cr, hs.state);
}

// RFC 8446 §4.4.2, §4.4.4, §7.1 — when the server requests client auth and
// no credentials are configured, the client sends Certificate(empty) then
// Finished while keeping app secrets derived through the server Finished.
test "clientFinished: sends empty Certificate before Finished for CertificateRequest" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy);
    hs.received_certificate_request = true;
    hs.certificate_request_context.clear();

    var peer = try hs.tx.clone();
    defer peer.deinit();

    var out: [256]u8 = undefined;
    const record = try hs.clientFinished(&out);
    try testing.expectEqual(.connected, hs.state);

    var dec_buf: [256]u8 = undefined;
    @memcpy(dec_buf[0..record.len], record);
    const dec = try peer.decrypt(dec_buf[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{
        0x0b, 0x00, 0x00, 0x04,
        0x00, 0x00, 0x00, 0x00,
    }, dec.content[0..8]);
    try testing.expectEqual(
        HandshakeType.finished,
        @as(HandshakeType, @fromBackingInt(dec.content[8])),
    );

    try testing.expectEqualSlices(u8, &.{
        0x9f, 0x02, 0x28, 0x3b, 0x6c, 0x9c, 0x07, 0xef,
        0xc2, 0x6b, 0xb9, 0xf2, 0xac, 0x92, 0xe3, 0x56,
    }, &hs.rx.aead.aes_128_gcm_sha256.data);
}

// RFC 8446 §4.4.2 — a client with no credentials sends an empty Certificate
// (request_context echoed) before Finished when the server sent
// CertificateRequest. No CertificateVerify is sent.
test "clientFinished: empty CertificateRequest with no credentials still finishes" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy);

    // No credentials, but simulate a CertificateRequest: clientFinished must
    // still emit the empty-Certificate + Finished path without hanging.
    hs.received_certificate_request = true;
    hs.certificate_request_context.clear();
    hs.offered_cr_signature_schemes.clear();

    var out: [4096]u8 = undefined;
    const record = try hs.clientFinished(&out);
    try testing.expect(record.len > 0);
}

// Isolate: fromP256Scalar + setCredentials alone (no clientFinished sign path).
test "client auth: setCredentials stores client credentials" {
    // ziglint-ignore: Z007 -- Fixture imports stay test-local for published packages (#66).
    const fixtures = @import("fixtures");
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    var signer: signature.PrivateKey = try .fromP256Scalar(
        fixtures.client_ecdsa_scalar[0..32],
    );
    defer signer.deinit();
    hs.setCredentials(&.{&fixtures.client_ecdsa_cert_der}, signer.signer());
    try testing.expect(hs.client_credentials != null);
}

// RFC 8446 §7.2 — KeyUpdate key ratchet. After the handshake, ratchet the
// client (sending) application key one generation and check the re-derived
// write key against the independently-computed next key (see the
// nextTrafficSecret vector in hkdf.zig).
test "ratchetClientKey: RFC 8446 §7.2 next application write key" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy);
    var out: [128]u8 = undefined;
    _ = try hs.clientFinished(&out);

    var rl = try hs.suite.ratchetClientKey();
    defer rl.deinit();
    try testing.expectEqualSlices(u8, &.{
        0x38, 0x79, 0xd8, 0x2f, 0x5f, 0x14, 0x05, 0x6e,
        0x62, 0x3f, 0x2c, 0xe5, 0xbf, 0xc6, 0x6f, 0xce,
    }, &rl.aead.aes_128_gcm_sha256.data);
}

fn expectHandshakeSecretsZero(suite: *const Suite) !void {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*s| {
            try testing.expect(mem.allEqual(u8, mem.asBytes(&s.handshake_secret), 0));
            try testing.expect(mem.allEqual(u8, mem.asBytes(&s.client_finished_key), 0));
            try testing.expect(mem.allEqual(u8, mem.asBytes(&s.server_finished_key), 0));
        },
    }
}

// Drive the RFC 8448 §3 handshake to connected; rx/tx carry application keys.
fn connectedTestClient() !ClientHandshake {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    errdefer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);
    try hs.processServerHello(&rfc8448_server_hello);
    var flight_buf: [1024]u8 = undefined;
    try hs.processFlight(rfc8448Fixture("server_flight.b64", &flight_buf), hs.policy);
    var out: [128]u8 = undefined;
    _ = try hs.clientFinished(&out);
    try expectHandshakeSecretsZero(&hs.suite);
    return hs;
}

test "handleRecord: application data resets both post-handshake flood counters" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    hs.post_handshake_key_update_count = 5;
    hs.post_handshake_new_session_ticket_count = 7;

    // The server's sending layer mirrors our rx (server app key, seq 0).
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    var rec_buf: [128]u8 = undefined;
    const app_record = try server_tx.encrypt(.application_data, "ping", &rec_buf);

    var rx_buf: [128]u8 = undefined;
    @memcpy(rx_buf[0..app_record.len], app_record);
    var out: [64]u8 = undefined;
    const ev = try hs.handleRecord(rx_buf[0..app_record.len], &out);
    try testing.expectEqualSlices(u8, "ping", ev.application_data);
    try testing.expectEqual(@as(u8, 0), hs.post_handshake_key_update_count);
    try testing.expectEqual(@as(u8, 0), hs.post_handshake_new_session_ticket_count);
}

// RFC 8446 §4.6.3, §5.2 — RX state is independent from an outstanding TX
// record; a KeyUpdate request ratchets RX without changing TX.
test "receiveRecord: RX progresses while a client TX record is pending" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();

    var client_out: [64]u8 = undefined;
    _ = try hs.sendApplicationData("blocked", &client_out);
    const tx_before = hs.txKtlsInfo();

    var peer_out: [128]u8 = undefined;
    const app = try server_tx.encrypt(.application_data, "ping", &peer_out);
    var app_record: [64]u8 = undefined;
    @memcpy(app_record[0..app.len], app);
    const app_event = try hs.receiveRecord(app_record[0..app.len]);
    try testing.expectEqualSlices(u8, "ping", app_event.application_data);

    const ku = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x01 };
    const update = try server_tx.encrypt(.handshake, &ku, &peer_out);
    var update_record: [64]u8 = undefined;
    @memcpy(update_record[0..update.len], update);
    const update_event = try hs.receiveRecord(update_record[0..update.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, update_event.key_update);
    try testing.expectEqual(tx_before, hs.txKtlsInfo());

    try testing.expectError(
        error.PendingWrite,
        hs.handleRecord(update_record[0..update.len], &client_out),
    );
}

// RFC 8446 §4.6.3, §5.3 — Linux kTLS supplies one decrypted record and owns
// its sequence number. The client still validates KeyUpdate and ratchets RX.
test "receiveKtlsRecord: client processes kernel-decrypted records" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    const rx_before = hs.rxKtlsInfo();
    const tx_before = hs.txKtlsInfo();
    var app = "ping".*;
    const app_event = try hs.receiveKtlsRecord(.application_data, &app);
    try testing.expectEqualSlices(u8, "ping", app_event.application_data);
    try testing.expectEqual(rx_before, hs.rxKtlsInfo());

    var update = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x01 };
    const update_event = try hs.receiveKtlsRecord(.handshake, &update);
    try testing.expectEqual(KeyUpdateRequest.update_requested, update_event.key_update);
    try testing.expectEqual(tx_before, hs.txKtlsInfo());
    const rx_after = hs.rxKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_before.key[0..rx_before.key_len],
        rx_after.key[0..rx_after.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_after.rec_seq);
    try testing.expect(hs.hasPendingKeyUpdateResponse());
    var blocked_out: [max_out_len]u8 = undefined;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        hs.sendApplicationData("blocked", &blocked_out),
    );
    try hs.ratchetKtlsTx(.update_not_requested);
    try testing.expect(!hs.hasPendingKeyUpdateResponse());
}

// RFC 8446 §5.1 — a KeyUpdate may follow another complete handshake message
// in its record. Linux does not pause when KeyUpdate is not byte zero, so the
// plaintext path must detect it and proactively install the new RX epoch.
test "receiveKtlsRecord: client finds KeyUpdate after NewSessionTicket" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var messages = [_]u8{
        0x04, 0x00, 0x00, 0x11,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x02, 0xaa, 0xbb, 0x00,
        0x02, 0xcc, 0xdd, 0x00,
        0x00, 0x18, 0x00, 0x00,
        0x01, 0x00,
    };
    const rx_before = hs.rxKtlsInfo();
    const event = try hs.receiveKtlsRecord(.handshake, &messages);
    try testing.expectEqual(KeyUpdateRequest.update_not_requested, event.key_update);
    const rx_after = hs.rxKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_before.key[0..rx_before.key_len],
        rx_after.key[0..rx_after.key_len],
    ));
}

// RFC 8446 §4.6.3 — an external record layer sends KeyUpdate under the old TX
// key, then asks the engine to derive the next epoch before later records.
test "ratchetKtlsTx: client advances only an idle TX epoch" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    const tx_before = hs.txKtlsInfo();
    const rx_before = hs.rxKtlsInfo();
    try hs.ratchetKtlsTx(.update_requested);
    const tx_after = hs.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_before.key[0..tx_before.key_len],
        tx_after.key[0..tx_after.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &tx_after.rec_seq);
    try testing.expectEqual(rx_before, hs.rxKtlsInfo());

    try testing.expect(!hs.hasPendingWrite());
    var out: [64]u8 = undefined;
    _ = try hs.sendApplicationData("pending", &out);
    try testing.expect(hs.hasPendingWrite());
    try testing.expectError(error.PendingWrite, hs.ratchetKtlsTx(.update_not_requested));
    hs.completeWrite();
    try testing.expect(!hs.hasPendingWrite());
}

// RFC 8446 §4.6.3 — a server KeyUpdate(update_requested) must ratchet our
// receive key and elicit our own KeyUpdate(update_not_requested), encrypted
// under the old send key. The event surfaces as `.key_update` carrying both
// epoch changes and the response record.
test "handleRecord: server KeyUpdate(update_requested) ratchets rx and responds" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    // Server's sending layer (mirrors our rx at seq 0) and our pre-ratchet
    // send-key mirror to decrypt the response. Capture the server's secret_0
    // before receive() ratchets our rx, so we can advance it independently.
    const server_secret_0 = hs.suite.sha256.server_app_secret;
    const rx_ktls_0 = hs.rxKtlsInfo();
    const tx_ktls_0 = hs.txKtlsInfo();
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    var client_send_mirror = try hs.tx.clone();
    defer client_send_mirror.deinit();

    const ku = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x01 }; // KeyUpdate(update_requested)
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try server_tx.encrypt(.handshake, &ku, &ku_buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    var out: [64]u8 = undefined;
    const ev = try hs.handleRecord(rx_buf[0..ku_wire.len], &out);

    // The event carries both epoch changes and the response record.
    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(true, ev.key_update.tx);
    const resp = ev.key_update.response.?;
    var resp_buf: [64]u8 = undefined;
    @memcpy(resp_buf[0..resp.len], resp);
    const dec = try client_send_mirror.decrypt(resp_buf[0..resp.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x18, 0x00, 0x00, 0x01, 0x00 }, dec.content);
    hs.completeWrite(); // acknowledge the response was sent
    const rx_ktls_1 = hs.rxKtlsInfo();
    const tx_ktls_1 = hs.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_ktls_0.key[0..rx_ktls_0.key_len],
        rx_ktls_1.key[0..rx_ktls_1.key_len],
    ));
    try testing.expect(!mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_ktls_1.rec_seq);
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &tx_ktls_1.rec_seq);

    // rx ratcheted: a following server record under the next key decrypts.
    // Advance the server's send secret independently (in lockstep with our rx).
    const H = hkdf.HkdfSha256;
    const server_secret_1 = H.nextTrafficSecret(server_secret_0);
    var server_tx_1 = try H.makeRecordLayer(.aes_128_gcm_sha256, server_secret_1);
    defer server_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try server_tx_1.encrypt(.application_data, "after", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev2 = try hs.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "after", ev2.application_data);
}

// RFC 8446 §5.1 — a KeyUpdate must end at a record boundary. Two KeyUpdates
// coalesced in one record is illegal (cf. Go CVE-2026-32283).
test "handleRecord: KeyUpdate not at record boundary is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();

    const ku_t = @backingInt(HandshakeType.key_update);
    const ku_nr = @backingInt(KeyUpdateRequest.update_not_requested);
    const two_kus = [_]u8{
        ku_t, 0x00, 0x00, 0x01, ku_nr,
        ku_t, 0x00, 0x00, 0x01, ku_nr,
    };
    var buf: [64]u8 = undefined;
    const wire_rec = try server_tx.encrypt(.handshake, &two_kus, &buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        hs.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §4.6.3 — KeyUpdateRequest only defines values 0 and 1.
test "handleRecord: invalid server KeyUpdate request is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();

    const invalid_ku = [_]u8{ @backingInt(HandshakeType.key_update), 0x00, 0x00, 0x01, 0x02 };
    var buf: [64]u8 = undefined;
    const wire_rec = try server_tx.encrypt(.handshake, &invalid_ku, &buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.IllegalParameter, hs.handleRecord(rx_buf[0..wire_rec.len], &out));
}

// RFC 8446 §4.6.3 — a server KeyUpdate(update_not_requested) ratchets only
// the receive key; no response is needed. The event surfaces as
// `.key_update` with rx=true, tx=false, response=null.
test "handleRecord: server KeyUpdate(update_not_requested) surfaces key_update rx only" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    const rx_ktls_0 = hs.rxKtlsInfo();
    const tx_ktls_0 = hs.txKtlsInfo();
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try server_tx.encrypt(.handshake, &ku, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    var out: [64]u8 = undefined;
    const ev = try hs.handleRecord(rx_buf[0..ku_wire.len], &out);

    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(false, ev.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);

    // RX material changed; TX material unchanged.
    const rx_ktls_1 = hs.rxKtlsInfo();
    const tx_ktls_1 = hs.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_ktls_0.key[0..rx_ktls_0.key_len],
        rx_ktls_1.key[0..rx_ktls_1.key_len],
    ));
    try testing.expect(mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_ktls_1.rec_seq);
}

// RFC 8446 §4.6.3, §7.2 — after a self-initiated sendKeyUpdate(.update_requested),
// TX ratchets inside that call. When the peer's response KeyUpdate(update_not_requested)
// arrives, the event surfaces rx=true, tx=false, response=null.
test "handleRecord: self-initiated sendKeyUpdate response surfaces rx only" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    const tx_ktls_0 = hs.txKtlsInfo();

    // Self-initiated KeyUpdate: TX ratchets inside the call.
    var out: [64]u8 = undefined;
    const ku_resp = try hs.sendKeyUpdate(&out, .update_requested);
    _ = ku_resp;
    hs.completeWrite();
    const tx_ktls_1 = hs.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));

    // Peer responds with KeyUpdate(update_not_requested) under the peer's
    // next TX key (which mirrors our next RX key). Build a mirror of our
    // pre-ratchet RX, then ratchet it to produce the peer's response.
    var peer_tx = try hs.rx.clone();
    defer peer_tx.deinit();
    const ku_nr = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try peer_tx.encrypt(.handshake, &ku_nr, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);

    const ev = try hs.handleRecord(rx_buf[0..ku_wire.len], &out);
    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(false, ev.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);

    // RX material changed again (second ratchet).
    const rx_ktls_1 = hs.rxKtlsInfo();
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_ktls_1.rec_seq);
}

// RFC 8446 §6.1 — close_notify is the only alert that cleanly closes.
// RFC 8446 §6 — alerts before handshake protection are plaintext records.
test "sendAlert: plaintext fatal alert before ServerHello" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    var out: [16]u8 = undefined;
    const rec = try hs.sendAlert(.decode_error, &out);
    try testing.expectEqualSlices(u8, &.{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x32 }, rec);
    try testing.expectError(error.PendingWrite, hs.sendAlert(.decode_error, &out));
}

// RFC 8446 §6.1 — close_notify is sent as a warning-level alert.
test "sendAlert: encrypted close_notify after handshake" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var peer = try hs.tx.clone();
    defer peer.deinit();

    var out: [64]u8 = undefined;
    const rec = try hs.sendAlert(.close_notify, &out);

    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(frame.ContentType.alert, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x00 }, dec.content);
}

test "handleRecord: close_notify returns closed" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();

    const close_notify = [_]u8{ 0x01, 0x00 }; // warning, close_notify
    var buf: [64]u8 = undefined;
    const wire_rec = try server_tx.encrypt(.alert, &close_notify, &buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expect(hs.lastPeerAlert() == null);
    try testing.expectEqual(Event.closed, try hs.handleRecord(rx_buf[0..wire_rec.len], &out));
    // RFC 8446 §6.1 — close_notify is a clean close, not a peer error alert;
    // it must not set lastPeerAlert (#85).
    try testing.expect(hs.lastPeerAlert() == null);
}

// RFC 8446 §6.2 — fatal alerts abort; they are not clean close_notify.
test "handleRecord: fatal alert returns PeerAlert" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();

    const fatal = [_]u8{ 0x02, 0x0a }; // fatal, unexpected_message
    var buf: [64]u8 = undefined;
    const wire_rec = try server_tx.encrypt(.alert, &fatal, &buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.PeerAlert, hs.handleRecord(rx_buf[0..wire_rec.len], &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §4.6.1 — a post-handshake NewSessionTicket is parsed and surfaced
// to the caller as a .new_session_ticket event (the caller calls
// deriveSessionTicket to store resumption material).
test "handleRecord: NewSessionTicket is surfaced as an event" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    const next_rx = try hs.suite.ratchetServerKey();
    hs.rx.deinit();
    hs.rx = next_rx;
    var out: [128]u8 = undefined;
    const ticket = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    var wire_buf: [128]u8 = undefined;
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    const record = try server_tx.encrypt(.handshake, &ticket, &wire_buf);
    const ev = try hs.handleRecord(record, &out);
    try testing.expect(ev == .new_session_ticket);
    const nst = ev.new_session_ticket;
    try testing.expectEqual(@as(u32, 0x00000e10), nst.ticket_lifetime);
    try testing.expectEqual(@as(u32, 0x12345678), nst.ticket_age_add);
    try testing.expectEqualSlices(u8, &.{0xaa}, nst.ticket_nonce);
    try testing.expectEqualSlices(u8, &.{0xbb}, nst.ticket);
    try testing.expectEqual(@as(?u32, null), nst.max_early_data_size);

    // The caller can derive a storable SessionTicket (PSK over the
    // resumption_master_secret + nonce).
    const session = try hs.deriveSessionTicket(nst);
    try testing.expectEqual(@as(usize, 1), session.identity.len);
    try testing.expectEqual(@as(u8, 0xbb), session.identity.constSlice()[0]);
    try testing.expectEqual(@as(u32, 0x12345678), session.ticket_age_add);
    try testing.expect(session.psk.len > 0);
}

// RFC 8448 §3/§4 — the live 1-RTT handshake (§3) must derive the
// resumption_master_secret that §4 uses to derive the ticket PSK. The vector
// matches hkdf.zig's standalone HkdfSha256 test, but here it is proven through
// the real clientFinished transcript path.
test "clientFinished: RFC 8448 §4 resumption_master_secret over the live transcript" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    switch (hs.suite) {
        .sha256 => |*s| {
            try testing.expect(s.resumption_master_valid);
            try testing.expectEqualSlices(u8, &.{
                0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
                0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
                0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
                0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
            }, &s.resumption_master.data);
            // RFC 8448 §4 ticket nonce is 00 00 -> the PSK used by the resumed
            // handshake.
            const psk = hkdf.HkdfSha256.resumptionPsk(s.resumption_master, &.{ 0x00, 0x00 });
            try testing.expectEqualSlices(u8, &.{
                0x4e, 0xcd, 0x0e, 0xb6, 0xec, 0x3b, 0x4d, 0x87,
                0xf5, 0xd6, 0x02, 0x8f, 0x92, 0x2c, 0xa4, 0xc5,
                0x85, 0x1a, 0x27, 0x7f, 0xd4, 0x13, 0x11, 0xc9,
                0xe6, 0x2d, 0x2c, 0x94, 0x92, 0xe1, 0xc4, 0xf3,
            }, &psk.data);
        },
        else => return error.UnexpectedSuite,
    }
}

// RFC 8446 §4.2.11.2 — startWithPsk encodes a ClientHello offering a PSK
// with the binder computed over the truncated prefix and patched in. Verify
// the binder matches an independent HMAC over the same prefix.
test "startWithPsk: binder matches an independent HMAC over the prefix" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    // Use the RFC 8448 §4 PSK (nonce 00 00 from the §3 resumption master) so
    // the binder key chain is the vector-tested one.
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var ticket: SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var out: [1024]u8 = undefined;
    const record = try hs.startWithPsk(&ticket, &out, false);
    const ch = record[frame.header_len..];

    // Re-derive the binder independently over the prefix (everything before
    // the binders list). The prefix length = ch.len - 2 (binders list len) - 2
    // (binder entry len) - 32 (binder).
    const prefix_len = ch.len - 2 - 1 - 32;
    const early = hkdf.HkdfSha256.pskEarlySecret(&psk.data);
    const binder_key = hkdf.HkdfSha256.resumptionBinderKey(early);
    const fin_key = hkdf.HkdfSha256.finishedKey(.{ .data = binder_key.data });
    var th: hkdf.HkdfSha256.TranscriptHash = undefined;
    Sha256.hash(ch[0..prefix_len], &th.data, .{});
    const expected = hkdf.HkdfSha256.binder(fin_key, &th);

    // The binder is at the end of the CH (last 32 bytes).
    try testing.expectEqualSlices(u8, &expected, ch[ch.len - 32 ..][0..32]);

    // The offered identity appears in the pre_shared_key extension.
    try testing.expect(mem.find(u8, ch, &identity) != null);
}

// RFC 8446 §4.2.11.1, §4.2.9, §7.1 — an external PSK has age zero and offers
// only psk_dhe_ke. Both entry points share every ClientHello byte through the
// binder prefix. Their binders differ because external and resumption PSKs use
// different labels.
test "startWithExternalPsk: shares the resumption ClientHello path" {
    const identity = "nvme0n1";
    const psk: [32]u8 = @splat(0x42);
    const keypairs: KeyPairs = .initWithP256(.generate(), try .generate());
    var resumption: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer resumption.deinit();
    var external: ClientHandshake = .init(.{
        .keypairs = keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer external.deinit();

    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    var resumption_out: [1024]u8 = undefined;
    var external_out: [1024]u8 = undefined;
    const expected = try resumption.startWithPsk(&ticket, &resumption_out, false);
    const record = try external.startWithExternalPsk(
        identity,
        &psk,
        .aes_128_gcm_sha256,
        &external_out,
    );
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    const prefix_len = frame.header_len + parsed.binders_offset;
    try testing.expectEqualSlices(u8, expected[0..prefix_len], record[0..prefix_len]);
    try testing.expect(!mem.eql(
        u8,
        expected[expected.len - 32 ..],
        record[record.len - 32 ..],
    ));
    try testing.expectEqualSlices(
        u8,
        &.{@backingInt(client_hello.PskKeyExchangeMode.psk_dhe_ke)},
        parsed.psk_key_exchange_modes.?,
    );
    try testing.expect(!parsed.offered_early_data);
    try testing.expectEqual(@as(usize, 0), parsed.alpn_protocols.len);
    try testing.expect(external.early_tx == null);

    const psk_ext = parsed.psk_ext.?;
    const age_offset = 2 + 2 + identity.len;
    try testing.expectEqual(@as(u32, 0), memx.readInt(u32, psk_ext[age_offset..][0..4]));
    var offers: client_hello.PskOfferIter = try .init(psk_ext);
    const offer = (try offers.next()).?;
    try testing.expectEqualStrings(identity, offer.identity);
    try testing.expectEqual(@as(usize, 32), offer.binder.len);
    try testing.expect((try offers.next()) == null);

    const H = hkdf.HkdfSha256;
    const early = H.pskEarlySecret(&psk);
    const binder_key = H.externalBinderKey(early);
    const fin_key = H.finishedKey(.{ .data = binder_key.data });
    var th: H.TranscriptHash = undefined;
    Sha256.hash(record[frame.header_len..][0..parsed.binders_offset], &th.data, .{});
    const expected_binder = H.binder(fin_key, &th);
    try testing.expectEqualSlices(u8, &expected_binder, offer.binder);
}

// RFC 8446 §4.2.11 — an external identity borrows caller storage and can
// exceed the 256-byte fixed capacity of a resumption SessionTicket.
test "startWithExternalPsk: accepts an identity longer than ticket storage" {
    const identity: [512]u8 = @splat(0x61);
    const psk: [32]u8 = @splat(0x42);
    var hs: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [2048]u8 = undefined;
    const record = try hs.startWithExternalPsk(
        &identity,
        &psk,
        .aes_128_gcm_sha256,
        &out,
    );
    const parsed = try client_hello.parse(record[frame.header_len..], .{});
    var offers: client_hello.PskOfferIter = try .init(parsed.psk_ext.?);
    try testing.expectEqualSlices(u8, &identity, (try offers.next()).?.identity);
}

// RFC 8446 §4.2.11 and RFC 9257 §6 — an external identity is non-empty and an
// external PSK carries at least 128 bits. Reject caller mistakes before encoding.
test "startWithExternalPsk: rejects an empty identity and a short key" {
    const psk: [32]u8 = @splat(0x42);
    var hs: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var out: [1024]u8 = undefined;
    try testing.expectError(
        error.EmptyIdentity,
        hs.startWithExternalPsk("", &psk, .aes_128_gcm_sha256, &out),
    );
    try testing.expectError(
        error.PskTooShort,
        hs.startWithExternalPsk("identity", psk[0..15], .aes_128_gcm_sha256, &out),
    );
    try testing.expectEqual(.start, hs.state);
    _ = try hs.startWithExternalPsk("identity", &psk, .aes_128_gcm_sha256, &out);
}

fn startExternalForTest(identity: []const u8, psk: []const u8, out: []u8) StartError![]const u8 {
    var hs: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    return hs.startWithExternalPsk(identity, psk, .aes_128_gcm_sha256, out);
}

// RFC 8446 §5.1 — one ClientHello record carries at most 2^14 bytes. The
// extension vector also retains its u16 bound at larger caller input sizes.
test "startWithExternalPsk: bounds the encoded ClientHello" {
    const psk: [32]u8 = @splat(0x42);
    var probe_out: [1024]u8 = undefined;
    const probe = try startExternalForTest("x", &psk, &probe_out);
    const overhead = probe.len - 1;
    const exact_identity_len = frame.max_plaintext_len + frame.header_len - overhead;

    var identity: [std.math.maxInt(u16)]u8 = @splat(0x61);
    var out: [std.math.maxInt(u16) + 1024]u8 = undefined;
    const exact = try startExternalForTest(identity[0..exact_identity_len], &psk, &out);
    try testing.expectEqual(frame.max_plaintext_len + frame.header_len, exact.len);
    try testing.expectError(
        error.ClientHelloTooLarge,
        startExternalForTest(identity[0 .. exact_identity_len + 1], &psk, &out),
    );
    try testing.expectError(
        error.ExtensionTooLong,
        startExternalForTest(&identity, &psk, &out),
    );
}

// RFC 8446 §5.1, §4.2.11 — the low-level PSK encoder reports extension
// overflow instead of treating it as an invariant violation.
test "encodeWithPsk rejects an oversized extension vector" {
    const identity: [std.math.maxInt(u16)]u8 = @splat(0x61);
    var out: [std.math.maxInt(u16) + 1024]u8 = undefined;
    try testing.expectError(
        error.ExtensionTooLong,
        client_hello.encodeWithPsk(&out, .{
            .random = .zero,
            .public_key = x25519.KeyPair.generate().public_key,
            .public_key_p256 = (try p256.KeyPair.generate()).public_key,
        }, .{
            .mode = .psk_dhe_ke,
            .identity = &identity,
            .obfuscated_ticket_age = 0,
            .binder_len = 32,
        }),
    );
}

// RFC 8446 §5.1, §4.2.11 — a large retained identity and an HRR cookie cannot
// overflow the ClientHello2 extension vector.
test "ClientHello2 encoder rejects oversized PSK extensions" {
    const identity: [std.math.maxInt(u16)]u8 = @splat(0x61);
    const offer: client_hello.RetryPsk = .{
        .identity = &identity,
        .obfuscated_ticket_age = 0,
        .binder_len = 32,
        .mode = .psk_dhe_ke,
    };
    const selected_group: NamedGroup = if (root.capabilities.supportsGroup(.client, .x25519))
        .x25519
    else
        .secp256r1;
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.ExtensionTooLong,
        client_hello.encodeRetry(&out, .{
            .random = .zero,
            .x25519_public_key = x25519.KeyPair.generate().public_key,
            .p256_public_key = (try p256.KeyPair.generate()).public_key,
            .selected_group = selected_group,
            .cookie = "cookie",
            .psk = offer,
        }),
    );
}

// RFC 8446 §5.1, §4.1.4 — a peer-supplied HRR cookie cannot push ClientHello2
// past the single-record plaintext limit.
test "processHelloRetryRequest rejects an oversized ClientHello2" {
    const group: NamedGroup = .secp256r1_mlkem768;
    if (!capabilities.supportsHybridGroup(.client, group)) return error.SkipZigTest;
    const identity: [16000]u8 = @splat(0x61);
    const psk: [32]u8 = @splat(0x42);
    var hs: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &.{group}, .initial_key_share = null },
    });
    defer hs.deinit();
    var ch1_out: [frame.max_plaintext_len + frame.header_len]u8 = undefined;
    _ = try hs.startWithExternalPsk(&identity, &psk, .aes_128_gcm_sha256, &ch1_out);
    hs.completeWrite();

    const cookie: [32]u8 = @splat(0x5a);
    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrWithCookieForTest(
        &hrr_buf,
        .aes_128_gcm_sha256,
        group,
        &cookie,
    );
    var ch2_out: [frame.max_plaintext_len + 2048]u8 = undefined;
    try testing.expectError(
        error.ClientHelloTooLarge,
        hs.processHelloRetryRequest(hrr, &ch2_out),
    );
}

// RFC 8446 §4.2.9, RFC 10024 §4.1 — psk_dhe_ke retains the configured
// hybrid supported-group and initial key-share policy.
test "startWithPsk: advertises configured RFC 10024 key share" {
    if (!capabilities.supportsHybridGroup(.client, .secp256r1_mlkem768))
        return error.SkipZigTest;

    const psk: [32]u8 = @splat(0x42);
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity("ticket");
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{
            .supported_groups = &.{.secp256r1_mlkem768},
            .initial_key_share = .secp256r1_mlkem768,
        },
    });
    defer hs.deinit();

    var out: [4096]u8 = undefined;
    const record = try hs.startWithPsk(&ticket, &out, false);
    const parsed = try client_hello.parse(record[frame.header_len..], .{});

    try testing.expect(parsed.groups.contains(.secp256r1_mlkem768));
    try testing.expectEqual(
        NamedGroup.secp256r1_mlkem768,
        parsed.hybrid_key_shares.get(0).group,
    );
    try testing.expect(parsed.psk_ext != null);
}

// RFC 8446 §4.2.10 — a client MUST NOT offer early_data unless the selected
// ticket permits sending early data.
test "startWithPsk: ticket without early-data permission omits early_data" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs: ClientHandshake = .init(try testConfig(x25519.KeyPair.generate()));
    defer hs.deinit();
    var out: [1024]u8 = undefined;
    const record = try hs.startWithPsk(&ticket, &out, true);
    const parsed = try client_hello.parse(record[frame.header_len..], .{});

    try testing.expect(!parsed.offered_early_data);
    try testing.expect(hs.early_tx == null);
}

const TestPskSelection = enum { declined, selected };

fn advanceZeroRttClientToEe(
    hs: *ClientHandshake,
    server_keypair: x25519.KeyPair,
    selection: TestPskSelection,
    suite: CipherSuite,
) !void {
    // The ServerHello repeats the group the client's first flight carried.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    var key_share: server_hello.KeyShare = if (offers_x25519)
        .{ .x25519 = server_keypair.public_key }
    else blk: {
        const seed: [32]u8 = @splat(0x5b);
        const p256_key = try p256.KeyPair.generateDeterministic(.init(seed));
        break :blk .{ .secp256r1 = p256_key.public_key };
    };
    var sh_buf: [256]u8 = undefined;
    const sh = switch (selection) {
        .declined => try server_hello.encodeWithKeyShare(
            &sh_buf,
            @splat(0xab),
            &.{},
            suite,
            &key_share,
        ),
        .selected => try server_hello.encodeWithKeyShareAndPsk(
            &sh_buf,
            @splat(0xab),
            &.{},
            suite,
            &key_share,
            0,
        ),
    };
    try hs.processServerHello(sh);
}

const accepted_early_data_ee = [_]u8{
    0x08, 0x00, 0x00, 0x06, 0x00, 0x04, 0x00, 0x2a, 0x00, 0x00,
};

// RFC 8446 §4.2.10, §4.5 — a server cannot accept early data when it declined
// the offered PSK; EndOfEarlyData is only valid for accepted 0-RTT.
test "EncryptedExtensions: rejects early_data when server declined PSK" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();
    try advanceZeroRttClientToEe(&hs, x25519.KeyPair.generate(), .declined, .aes_128_gcm_sha256);

    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(&accepted_early_data_ee, hs.policy),
    );
    try testing.expect(!hs.server_accepted_early_data);
}

// RFC 8446 §4.2.10, §4.5 — accepting early data requires installed client
// early traffic keys so the client can send EndOfEarlyData.
test "EncryptedExtensions: rejects early_data without early traffic keys" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();
    try advanceZeroRttClientToEe(&hs, x25519.KeyPair.generate(), .selected, .aes_128_gcm_sha256);
    hs.early_tx.?.deinit();
    hs.early_tx = null;

    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(&accepted_early_data_ee, hs.policy),
    );
    try testing.expect(!hs.server_accepted_early_data);
}

// RFC 8446 §4.2.10, §4.5 — 0-RTT is incompatible with HelloRetryRequest, so
// a post-HRR server cannot accept early data.
test "EncryptedExtensions: rejects early_data after HelloRetryRequest" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();
    try advanceZeroRttClientToEe(&hs, x25519.KeyPair.generate(), .selected, .aes_128_gcm_sha256);
    hs.retry_selected_group = .secp256r1;

    try testing.expectError(
        error.UnexpectedMessage,
        hs.processFlight(&accepted_early_data_ee, hs.policy),
    );
    try testing.expect(!hs.server_accepted_early_data);
}

// RFC 8446 §4.2.11.2 — a server selecting the offered PSK MUST negotiate a
// cipher suite with the same hash as the PSK's original cipher suite.
test "processServerHello rejects selected PSK with incompatible cipher suite hash" {
    const psk: [48]u8 = @splat(0x42);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    const client_keypair = x25519.KeyPair.generate();
    const server_keypair = x25519.KeyPair.generate();
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: SessionTicket = .init(0, 0, .aes_256_gcm_sha384, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    var client_out: [1024]u8 = undefined;
    _ = try client.startWithPsk(&ticket, &client_out, false);

    // The ServerHello repeats the group the client's first flight carried.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    var key_share: server_hello.KeyShare = if (offers_x25519)
        .{ .x25519 = server_keypair.public_key }
    else blk: {
        const seed: [32]u8 = @splat(0x5b);
        const p256_key = try p256.KeyPair.generateDeterministic(.init(seed));
        break :blk .{ .secp256r1 = p256_key.public_key };
    };
    var server_hello_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShareAndPsk(
        &server_hello_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
        0,
    );
    try testing.expectError(error.IllegalParameter, client.processServerHello(sh));
    try testing.expect(!client.server_selected_psk);
}

// RFC 8446 §4.2.11, §4.4.4 — PSK-offering client rejects a bare Finished when the
// server did not select a PSK (declined-PSK client gets pure-DHE keys and must
// see a full authenticated flight), and still accepts the legitimate PSK
// fast-path when the server does select it. Regression for #73.
test "handleRecord: PSK-offering client rejects bare Finished unless server selected PSK" {
    try skipOutsideDefaultFirstFlight();
    const psk_bytes: [32]u8 = @splat(0x42);
    const identity_bytes = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    // Common setup: client offers a PSK, server has its own ephemeral keypair.
    const client_kp = x25519.KeyPair.generate();
    const server_kp = x25519.KeyPair.generate();
    var server_ks: server_hello.KeyShare = serverShareForTest(server_kp);

    var ticket: SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity_bytes);
    ticket.psk.appendSliceAssumeCapacity(&psk_bytes);

    const empty_ee = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    const fake_finished: [4 + 32]u8 = .{ 0x14, 0x00, 0x00, 0x20 } ++ @as([32]u8, @splat(0xaa));

    // ---- Adversarial case: server declines the PSK but tries a bare Finished. ----
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_kp),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client.policy.insecure_no_chain_anchor = true;
    defer client.deinit();

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, false);
    client.completeWrite();
    _ = ch_record;

    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
    );
    try client.processServerHello(sh);

    // The server did not select the PSK, but the client offered one.
    try testing.expect(!client.server_selected_psk);
    try testing.expect(client.offered_psk != null);

    // Encrypt EE + bare Finished under the pure DHE handshake key (the server's
    // write key equals the client's rx key when no PSK was selected).
    var server_tx = try client.rx.clone();
    defer server_tx.deinit();
    var no_psk_flight: [64]u8 = undefined;
    @memcpy(no_psk_flight[0..empty_ee.len], &empty_ee);
    @memcpy(no_psk_flight[empty_ee.len .. empty_ee.len + fake_finished.len], &fake_finished);
    var no_psk_record_buf: [1024]u8 = undefined;
    const no_psk_record = try server_tx.encrypt(
        .handshake,
        no_psk_flight[0 .. empty_ee.len + fake_finished.len],
        &no_psk_record_buf,
    );

    var no_psk_mutable: [1024]u8 = undefined;
    @memcpy(no_psk_mutable[0..no_psk_record.len], no_psk_record);
    try testing.expectError(
        error.UnexpectedMessage,
        client.handleRecord(no_psk_mutable[0..no_psk_record.len], &client_out),
    );
    try testing.expect(!client.isConnected());
    try testing.expect(client.state != .connected);

    // ---- Legitimate case: server selects the PSK and sends a valid bare Finished. ----
    var client2: ClientHandshake = .init(.{
        .keypairs = try .init(client_kp),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client2.policy.insecure_no_chain_anchor = true;
    defer client2.deinit();

    var client2_out: [4096]u8 = undefined;
    const ch2_record = try client2.startWithPsk(&ticket, &client2_out, false);
    client2.completeWrite();
    const ch2 = ch2_record[frame.header_len..];

    var sh2_buf: [256]u8 = undefined;
    const sh2 = try server_hello.encodeWithKeyShareAndPsk(
        &sh2_buf,
        @splat(0xcd),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
        0,
    );
    try client2.processServerHello(sh2);

    try testing.expect(client2.server_selected_psk);
    try testing.expect(client2.offered_psk != null);

    // Compute the valid server Finished for the PSK fast path independently.
    var dhe: [x25519.secret_length]u8 = undefined;
    defer crypto.secureZero(u8, &dhe);
    try x25519.sharedSecret(client_kp.secret_key, server_kp.public_key, &dhe);
    const early = hkdf.HkdfSha256.pskEarlySecret(&psk_bytes);
    const hs_secret = hkdf.HkdfSha256.handshakeSecret(early, &dhe);

    var sha_sh: Sha256 = .init(.{});
    sha_sh.update(ch2);
    sha_sh.update(sh2);
    var th_sh: [32]u8 = undefined;
    sha_sh.final(&th_sh);
    const server_secret = hkdf.HkdfSha256.serverHandshakeTrafficSecret(
        hs_secret,
        &hkdf.HkdfSha256.TranscriptHash.init(th_sh),
    );
    const server_fin_key = hkdf.HkdfSha256.finishedKey(server_secret);

    var sha_ee: Sha256 = .init(.{});
    sha_ee.update(ch2);
    sha_ee.update(sh2);
    sha_ee.update(&empty_ee);
    var th_ee: [32]u8 = undefined;
    sha_ee.final(&th_ee);

    var fin_buf: [64]u8 = undefined;
    const fin = try finished.encode(Sha256, &fin_buf, &server_fin_key.data, &th_ee);

    // Encrypt EE + valid Finished under the PSK+DHE handshake key.
    var server_tx2 = try client2.rx.clone();
    defer server_tx2.deinit();
    var psk_flight: [128]u8 = undefined;
    @memcpy(psk_flight[0..empty_ee.len], &empty_ee);
    @memcpy(psk_flight[empty_ee.len .. empty_ee.len + fin.len], fin);
    var psk_record_buf: [1024]u8 = undefined;
    const psk_record = try server_tx2.encrypt(
        .handshake,
        psk_flight[0 .. empty_ee.len + fin.len],
        &psk_record_buf,
    );

    var psk_mutable: [1024]u8 = undefined;
    @memcpy(psk_mutable[0..psk_record.len], psk_record);
    const ev = try client2.handleRecord(psk_mutable[0..psk_record.len], &client2_out);
    try testing.expect(ev == .write);
    try testing.expect(client2.isConnected());
}

// RFC 8446 §4.6.1 — servers may send multiple NewSessionTicket messages;
// their burst accounting must not consume the KeyUpdate flood budget.
test "handleRecord: accepts 17 consecutive NewSessionTickets" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();

    const ticket = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    var wire_buf: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    for (0..17) |_| {
        const record = try server_tx.encrypt(.handshake, &ticket, &wire_buf);
        const ev = try hs.handleRecord(record, &out);
        try testing.expect(ev == .new_session_ticket);
    }
}

// RFC 8446 §4.6.1 — an excessive burst of NewSessionTickets is rejected with
// a ticket-specific error rather than being mislabeled as a KeyUpdate flood.
test "handleRecord: NewSessionTicket flood is rejected with ticket-specific error" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();

    const ticket = [_]u8{
        0x04, 0x00, 0x00, 0x0f,
        0x00, 0x00, 0x0e, 0x10,
        0x12, 0x34, 0x56, 0x78,
        0x01, 0xaa, 0x00, 0x01,
        0xbb, 0x00, 0x00,
    };
    var wire_buf: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    var count: usize = 0;
    const result = while (count < max_post_handshake_new_session_tickets + 1) : (count += 1) {
        const record = try server_tx.encrypt(.handshake, &ticket, &wire_buf);
        _ = hs.handleRecord(record, &out) catch |err| break err;
    } else error.NoError;
    try testing.expectEqual(error.TooManyNewSessionTickets, result);
}

test "handleRecord: malformed NewSessionTicket is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    const next_rx = try hs.suite.ratchetServerKey();
    hs.rx.deinit();
    hs.rx = next_rx;
    var out: [128]u8 = undefined;
    const bad_ticket = [_]u8{ 0x04, 0x00, 0x00, 0x00 };
    var wire_buf: [128]u8 = undefined;
    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    const record = try server_tx.encrypt(.handshake, &bad_ticket, &wire_buf);
    try testing.expectError(error.UnexpectedEof, hs.handleRecord(record, &out));
}

// RFC 8446 §4.6.3 — consecutive KeyUpdates remain independently bounded.
test "handleRecord: KeyUpdate flood is rejected" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var out: [64]u8 = undefined;

    // Each iteration sends one KeyUpdate(update_not_requested) record. The
    // server advances its send key after each, in lockstep with our rx ratchet;
    // track the server's secret independently of hs.
    const H = hkdf.HkdfSha256;
    var server_secret = hs.suite.sha256.server_app_secret;
    var i: usize = 0;
    const result = while (i < max_post_handshake_key_updates + 1) : (i += 1) {
        var server_tx = try H.makeRecordLayer(.aes_128_gcm_sha256, server_secret);
        defer server_tx.deinit();
        const ku = [_]u8{ 0x18, 0x00, 0x00, 0x01, 0x00 };
        var ku_buf: [64]u8 = undefined;
        const ku_wire = try server_tx.encrypt(.handshake, &ku, &ku_buf);
        var rx_buf: [64]u8 = undefined;
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);
        server_secret = H.nextTrafficSecret(server_secret);
        _ = hs.handleRecord(rx_buf[0..ku_wire.len], &out) catch |e| break e;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);
}

// RFC 8446 §5.1 — empty application-data records are valid TLS 1.3 but
// carry no user data. They must not reset the KeyUpdate flood counter;
// otherwise an attacker can interleave empty records to bypass the cap.
test "handleRecord: empty application data does not reset flood counters" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    hs.post_handshake_key_update_count = 7;
    hs.post_handshake_new_session_ticket_count = 9;

    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const app_record = try server_tx.encrypt(.application_data, "", &rec_buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..app_record.len], app_record);
    var out: [64]u8 = undefined;
    const ev = try hs.handleRecord(rx_buf[0..app_record.len], &out);
    try testing.expectEqualSlices(u8, "", ev.application_data);
    try testing.expectEqual(@as(u8, 7), hs.post_handshake_key_update_count);
    try testing.expectEqual(@as(u8, 9), hs.post_handshake_new_session_ticket_count);
}

// RFC 8446 §4.6.3, §5.1 — the KeyUpdate flood cap must fire even when
// empty application-data records are interleaved between KeyUpdates.
test "handleRecord: KeyUpdate flood cap fires despite empty app-data interleaving" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var out: [64]u8 = undefined;

    const H = hkdf.HkdfSha256;
    var server_secret = hs.suite.sha256.server_app_secret;
    var peer_tx = try H.makeRecordLayer(.aes_128_gcm_sha256, server_secret);

    var i: usize = 0;
    const result = while (i < max_post_handshake_key_updates + 1) : (i += 1) {
        const ku = [_]u8{
            @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
            @backingInt(KeyUpdateRequest.update_not_requested),
        };
        var ku_buf: [64]u8 = undefined;
        const ku_wire = try peer_tx.encrypt(.handshake, &ku, &ku_buf);
        var rx_buf: [64]u8 = undefined;
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);

        peer_tx.deinit();
        server_secret = H.nextTrafficSecret(server_secret);

        _ = hs.handleRecord(rx_buf[0..ku_wire.len], &out) catch |e| break e;

        peer_tx = try H.makeRecordLayer(.aes_128_gcm_sha256, server_secret);
        var app_buf: [32]u8 = undefined;
        const app_wire = try peer_tx.encrypt(.application_data, "", &app_buf);
        @memcpy(rx_buf[0..app_wire.len], app_wire);
        _ = hs.handleRecord(rx_buf[0..app_wire.len], &out) catch |e| break e;

        const cloned = try peer_tx.clone();
        peer_tx.deinit();
        peer_tx = cloned;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);
}

/// Whether the ClientHello record carries a server_name extension.
fn hasServerNameExtension(record: []const u8) bool {
    const readU16 = struct {
        fn read(bytes: []const u8) u16 {
            return mem.readInt(u16, bytes[0..2], .big);
        }
    }.read;
    // Record header, handshake header, legacy_version, random.
    var i: usize = frame.header_len + 4 + 2 + 32;
    i += 1 + record[i]; // legacy_session_id
    i += 2 + readU16(record[i..]); // cipher_suites
    i += 1 + record[i]; // legacy_compression_methods
    const end = i + 2 + readU16(record[i..]); // extensions
    i += 2;
    const sni_type: u16 = @backingInt(extension_type.ExtensionType.server_name);
    while (i < end) {
        const value_len = readU16(record[i + 2 ..]);
        if (readU16(record[i..]) == sni_type) return true;
        i += 4 + value_len;
    }
    return false;
}

// RFC 8446 §4.1.2, §4.4.2.2 — Config.host_name is the single source for SNI
// (server_name extension) and certificate SAN validation.
test "start: uses Config host_name for SNI and policy" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try .init(rfc8448_client_keypair),
        .host_name = "example.com",
        .now_sec = 0,
        .random = .{ .data = @splat(0xaa) },
    });
    defer hs.deinit();
    var out: [256]u8 = undefined;
    const record = try hs.start(&out);
    try testing.expectEqualStrings("example.com", hs.policy.host_name.?);
    try testing.expect(hasServerNameExtension(record));
}

// RFC 6066 §3 — a literal IPv4 or IPv6 address is not a HostName. An
// address-literal host still verifies, against iPAddress SANs (RFC 9525
// §6.2.1), and puts nothing in the server_name extension.
test "start: an address-literal host sends no SNI" {
    const literals = [_][]const u8{
        "127.0.0.1",
        "::1",
        "2001:db8::1",
        "::ffff:127.0.0.1",
    };
    for (literals) |literal| {
        var hs: ClientHandshake = .init(.{
            .keypairs = try .init(rfc8448_client_keypair),
            .host_name = literal,
            .now_sec = 0,
            .random = .{ .data = @splat(0xaa) },
        });
        defer hs.deinit();
        var out: [512]u8 = undefined;
        const record = try hs.start(&out);
        try testing.expect(!hasServerNameExtension(record));
        // Dropping SNI must not drop the check.
        try testing.expectEqualStrings(literal, hs.policy.host_name.?);
    }
}

// RFC 8446 §5 — the full driver path: pump real wire records through
// handleRecord (plaintext ServerHello, a ChangeCipherSpec to discard, then the
// encrypted flight) and confirm it auto-emits the client Finished as .write and
// reaches connected. The emitted record decrypts to the RFC 8448 §3 client
// Finished.
test "handleRecord: drives RFC 8448 §3 handshake to connected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.policy.insecure_no_chain_anchor = true;
    hs.injectClientHello(&rfc8448_client_hello);

    var out: [256]u8 = undefined;

    // ServerHello as a plaintext handshake record (header + 90-byte body).
    var sh_record = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x5a } ++ rfc8448_server_hello;
    try testing.expectEqual(Event.none, try hs.handleRecord(&sh_record, &out));
    try testing.expectEqual(.wait_ee, hs.state);

    // Mirror of the client handshake-traffic encryptor (seq 0), captured before
    // the flight completes and swaps tx to the application key.
    var peer = try hs.tx.clone();
    defer peer.deinit();

    // ChangeCipherSpec — middlebox compat, discarded (RFC 8446 §D.4).
    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectEqual(Event.none, try hs.handleRecord(&ccs, &out));
    try testing.expectEqual(.wait_ee, hs.state);

    // Encrypted server flight: completes the handshake and emits client Finished.
    var flight_buf: [1024]u8 = undefined;
    const flight = rfc8448Fixture("server_flight_record.b64", &flight_buf);
    const ev = try hs.handleRecord(flight, &out);
    try testing.expect(hs.isConnected());

    var dec_buf: [128]u8 = undefined;
    @memcpy(dec_buf[0..ev.write.len], ev.write);
    const dec = try peer.decrypt(dec_buf[0..ev.write.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &rfc8448_client_finished, dec.content);
}

// RFC 8446 §2 and §4.4.4 — server application data can precede receipt of client Finished.
// RFC 8448 §3 supplies independent server application keys and handshake records.
test "0.5-RTT: coalesced server data precedes client Finished delivery" {
    const paths: []const enum { record, flight } = &.{ .record, .flight };
    for (paths) |path| {
        var hs = try flightReadyClient();
        defer hs.deinit();
        var server_handshake_rx = try hs.tx.clone();
        defer server_handshake_rx.deinit();
        var server_app: RecordLayer = try .init(
            .{ .aes_128_gcm_sha256 = .init(.{
                0x9f, 0x02, 0x28, 0x3b, 0x6c, 0x9c, 0x07, 0xef,
                0xc2, 0x6b, 0xb9, 0xf2, 0xac, 0x92, 0xe3, 0x56,
            }) },
            .init(.{ 0xcf, 0x78, 0x2b, 0x88, 0xdd, 0x83, 0x54, 0x9a, 0xad, 0xf1, 0xe9, 0x84 }),
        );
        defer server_app.deinit();
        var transport: [2048]u8 = undefined;
        const flight = rfc8448Fixture("server_flight_record.b64", &transport);
        const plaintext = "server data before client Finished";
        const app = try server_app.encrypt(.application_data, plaintext, transport[flight.len..]);
        const wire_len = flight.len + app.len;
        var client_output: [256]u8 = undefined;
        const pending = switch (path) {
            .record => (try hs.handleRecord(transport[0..flight.len], &client_output)).write,
            .flight => blk: {
                const decrypted = try hs.rx.decrypt(transport[0..flight.len]);
                try hs.processFlight(decrypted.content, hs.policy);
                try testing.expectEqual(.send_finished, hs.state);
                break :blk try hs.clientFinished(&client_output);
            },
        };
        try testing.expect(hs.isConnected());
        var saved: [256]u8 = undefined;
        @memcpy(saved[0..pending.len], pending);
        const app_record = transport[flight.len..wire_len];
        if (path == .record) {
            var scratch: [128]u8 = undefined;
            try testing.expectError(error.PendingWrite, hs.handleRecord(app_record, &scratch));
        }
        // The peer has not consumed client Finished. RX must still make progress.
        const result = hs.receiveRecord(app_record);
        const failure: ?ReceiveError = if (result) |_| null else |err| err;
        try testing.expectEqual(@as(?ReceiveError, null), failure);
        const received = try result;
        try testing.expect(received == .application_data);
        try testing.expectEqualStrings(plaintext, received.application_data);
        try testing.expectEqualSlices(u8, saved[0..pending.len], pending);
        // Only now does the peer receive and decrypt client Finished.
        const finished_record = try server_handshake_rx.decrypt(saved[0..pending.len]);
        try testing.expectEqual(.handshake, finished_record.content_type);
        try testing.expectEqualSlices(u8, &rfc8448_client_finished, finished_record.content);
        if (path == .record) hs.completeWrite();
    }
}

// A produced .write must be acknowledged (completeWrite) before the engine
// will accept another call — so a dropped write can't silently desync.
test "handleRecord: unacknowledged write blocks further calls" {
    var hs = try connectedTestClient();
    defer hs.deinit();
    var out: [128]u8 = undefined;
    _ = try hs.sendApplicationData("one", &out); // sets pending_write
    try testing.expectError(error.PendingWrite, hs.sendApplicationData("two", &out));
    hs.completeWrite();
    _ = try hs.sendApplicationData("three", &out); // unblocked
}

// RFC 8446 §5.2 — an emitted early-data record consumes the write slot until
// the caller acknowledges it, preventing record-sequence desynchronization.
test "sendEarlyData: unacknowledged write blocks further early data" {
    const psk: [32]u8 = @splat(0x42);
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&.{0x01});
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs: ClientHandshake = .init(try testConfig(x25519.KeyPair.generate()));
    defer hs.deinit();
    var out: [1024]u8 = undefined;
    _ = try hs.startWithPsk(&ticket, &out, true);
    hs.completeWrite();

    _ = try hs.sendEarlyData("one", &out);
    try testing.expectError(error.PendingWrite, hs.sendEarlyData("two", &out));
    hs.completeWrite();
    _ = try hs.sendEarlyData("three", &out);
}

// RFC 8446 §5.1 — handshake records cannot carry zero-length fragments.
test "handleRecord: zero-length plaintext handshake is rejected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var rec = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x00 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&rec, &out));
}

// RFC 8446 §5.1 — an encrypted handshake record still must contain a handshake message.
test "handleRecord: zero-length encrypted handshake is rejected" {
    var hs = try flightReadyClient();
    defer hs.deinit();

    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const rec = try server_tx.encrypt(.handshake, "", &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, hs.handleRecord(wire[0..rec.len], &out));
}

// RFC 8446 §5.4 — all-zero TLSInnerPlaintext has no content type and maps to
// unexpected_message.
test "handleRecord: all-zero inner plaintext maps to unexpected_message" {
    var hs = try connectedTestClient();
    defer hs.deinit();

    var server_tx = try hs.rx.clone();
    defer server_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const rec = try encryptAllZeroInnerForTest(&server_tx, 3, &rec_buf);

    var wire: [64]u8 = undefined;
    @memcpy(wire[0..rec.len], rec);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, hs.handleRecord(wire[0..rec.len], &out));

    var peer = try hs.tx.clone();
    defer peer.deinit();
    const alert_record = try hs.sendAlert(.unexpected_message, &out);
    try expectEncryptedAlert(&peer, alert_record, .unexpected_message);
}

// rx isn't installed until ServerHello; an encrypted record arriving in wait_sh
// must be rejected rather than decrypted with an undefined key.
test "handleRecord: application_data before ServerHello is rejected" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello); // state = wait_sh
    var rec = [_]u8{ 0x17, 0x03, 0x03, 0x00, 0x05 } ++ @as([5]u8, @splat(0));
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&rec, &out));
}

// Handshake-message iterator over a coalesced payload.
test "HandshakeReader: splits coalesced messages" {
    // Two messages: EncryptedExtensions (0x08, empty) then Finished (0x14, 4-byte body).
    const payload = [_]u8{
        0x08, 0x00, 0x00, 0x02, 0x00, 0x00,
        0x14, 0x00, 0x00, 0x04, 0xde, 0xad,
        0xbe, 0xef,
    };
    var hr: HandshakeReader = .init(&payload);

    const ee = (try hr.next()).?;
    try testing.expectEqual(.encrypted_extensions, ee.type);
    try testing.expectEqualSlices(u8, payload[0..6], ee.raw);

    const fin = (try hr.next()).?;
    try testing.expectEqual(.finished, fin.type);
    try testing.expectEqualSlices(u8, payload[6..14], fin.raw);

    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());
}

test "HandshakeReader: truncated body is UnexpectedEof" {
    const payload = [_]u8{ 0x14, 0x00, 0x00, 0x04, 0xde, 0xad }; // claims 4, has 2
    var hr: HandshakeReader = .init(&payload);
    try testing.expectError(error.UnexpectedEof, hr.next());
}

// Fuzz targets (run with `just fuzz 100K`): the inbound parsers must
// reject arbitrary bytes with an error, never crash.

fn fuzzHandshakeReader(_: void, input: []const u8) anyerror!void {
    var hr: HandshakeReader = .init(input);
    while (hr.next() catch return) |_| {}
}

test "fuzz: HandshakeReader handles arbitrary input" {
    try fuzz_compat.fuzzBytes(fuzzHandshakeReader, {}, .{});
}

// Drive an arbitrary decrypted flight through the state machine from wait_ee.
fn fuzzProcessFlight(_: void, input: []const u8) anyerror!void {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);
    hs.processServerHello(&rfc8448_server_hello) catch return;
    _ = hs.processFlight(input, hs.policy) catch return;
}

test "fuzz: processFlight handles arbitrary decrypted bytes" {
    // Structured seeds exercise the state-machine paths the empty corpus
    // never reaches in the deterministic test build. The EE seed drives
    // wait_ee -> wait_cert_or_cr (the surface where the H4 PSK fast-path
    // auth bypass was found); the bare-Finished seed exercises the fast-path
    // guard; the Cert seed exercises the wait_cert_or_cr certificate arm.
    const empty_ee = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    const bare_finished = [_]u8{ 0x14, 0x00, 0x00, 0x20 } ++ @as([32]u8, @splat(0));
    const empty_cert = [_]u8{ 0x0b, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00 };
    try fuzz_compat.fuzzBytes(fuzzProcessFlight, {}, .{
        .corpus = &.{ &empty_ee, &bare_finished, &empty_cert },
    });
}

// RFC 8446 §4.2.10, §4.4, §4.5 — dedicated 0-RTT client state-machine fuzz
// target. The client offers a PSK ticket that permits early data and only
// advertises X25519 in the key_share, leaving secp256r1 available for a valid
// HelloRetryRequest. The input is treated as a sequence of inbound TLS records
// fed to handleRecord; the target asserts the 0-RTT invariants without panicking.
fn setupZeroRttClientForFuzz(
    ticket: *const SessionTicket,
    alpn_protocols: AlpnProtocols,
) !ClientHandshake {
    var hs: ClientHandshake = .init(.{
        .keypairs = .initWithP256(
            rfc8448_client_keypair,
            try p256.KeyPair.generateDeterministic(p256_client_seed),
        ),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .alpn_protocols = alpn_protocols,
    });
    errdefer hs.deinit();

    // Build a ClientHello with PSK + early_data but no P-256 key_share entry,
    // so a HelloRetryRequest selecting secp256r1 is valid (RFC 8446 §4.2.8).
    var ch_buf: [2048]u8 = undefined;
    // Omitting the P-256 share keeps a HelloRetryRequest that selects
    // secp256r1 valid. An approved-only build has no X25519 share, so P-256
    // has to carry the flight there and the HRR scenario does not apply.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    const p256_share: ?p256.PublicKey = if (offers_x25519)
        null
    else
        hs.keypairs.p256.public_key;
    const r = try client_hello.encodeWithPsk(&ch_buf, .{
        .random = hs.random,
        .public_key = hs.keypairs.x25519.public_key,
        .public_key_p256 = p256_share,
        .server_name = hs.policy.host_name,
        .alpn_protocols = hs.alpn_protocols,
    }, .{
        .mode = .psk_dhe_ke,
        .identity = ticket.identity.constSlice(),
        .obfuscated_ticket_age = ticket.ticket_age_add,
        // Binder length for SHA-256 suites, and 0-RTT is offered.
        .binder_len = 32,
        .early_data = .offer,
    });
    const ch = r.msg;

    // Compute the PSK binder over the truncated prefix and patch it in.
    // RFC 8446 §4.2.11.2.
    const H = hkdf.HkdfSha256;
    const early = H.pskEarlySecret(ticket.psk.constSlice());
    const binder_key = H.resumptionBinderKey(early);
    const fin_key = H.finishedKey(.{ .data = binder_key.data });
    var th: H.TranscriptHash = undefined;
    Sha256.hash(ch[0..r.prefix_len], &th.data, .{});
    const binder = H.binder(fin_key, &th);
    @memcpy(ch[r.binder_offset..][0..32], &binder);

    // Record the offered PSK so processServerHello can use it.
    hs.offered_psk = ticket.psk.constSlice();
    hs.offered_psk_cipher_suite = ticket.cipher_suite;
    hs.offered_psk_alpn = ticket.alpn_protocol.constSlice();
    hs.injectClientHello(ch);

    // Derive the client_early_traffic_secret over the full ClientHello and
    // install the early-data RecordLayer. RFC 8446 §4.2.10, §7.1.
    var full_th: H.TranscriptHash = undefined;
    Sha256.hash(ch, &full_th.data, .{});
    const early_traffic = H.clientEarlyTrafficSecret(early, &full_th);
    hs.early_tx = try H.makeRecordLayer(ticket.cipher_suite, early_traffic);

    return hs;
}

fn fuzzZeroRttClient(_: void, input: []const u8) anyerror!void {
    const psk_bytes: [32]u8 = @splat(0x42);
    const identity_bytes = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var ticket: SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 0x4000);
    ticket.identity.appendSliceAssumeCapacity(&identity_bytes);
    ticket.psk.appendSliceAssumeCapacity(&psk_bytes);

    var hs: ClientHandshake = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();

    var out: [4096]u8 = undefined;
    var pos: usize = 0;
    while (pos + frame.header_len <= input.len) {
        const hdr = frame.parseHeader(input[pos..]) catch {
            pos += 1;
            continue;
        };
        const body_len = hdr.length();
        const end = pos + frame.header_len + body_len;
        if (end > input.len or end - pos > max_out_len) {
            pos += 1;
            continue;
        }

        var rec: [max_out_len]u8 = undefined;
        @memcpy(rec[0 .. end - pos], input[pos..end]);

        const ev = hs.handleRecord(rec[0 .. end - pos], &out) catch |err| {
            if (err == error.PendingWrite) hs.completeWrite();
            pos = end;
            continue;
        };
        switch (ev) {
            .write => hs.completeWrite(),
            .key_update => |ku| if (ku.response != null) hs.completeWrite(),
            else => {},
        }
        pos = end;
    }

    // Invariant: HRR invalidates the early-data offer (RFC 8446 §4.1.4).
    if (hs.retry_selected_group != null) {
        try testing.expect(hs.early_tx == null);
    }
    // Invariant: early data is rejected unless the server signals acceptance
    // in EncryptedExtensions. Once the flight advances past EE, a declined
    // offer must have cleared early_tx. RFC 8446 §4.2.10, §4.5.
    if (!hs.server_accepted_early_data and
        hs.state != .start and hs.state != .wait_sh and hs.state != .wait_ee)
    {
        try testing.expect(hs.early_tx == null);
    }
    // Invariant: a rejected early-data offer must not leave early_tx active
    // once the handshake completes (app-traffic keys are derived from the
    // handshake secret, not the early secret). RFC 8446 §4.2.10, §4.5.
    if (hs.state == .connected and !hs.server_accepted_early_data) {
        try testing.expect(hs.early_tx == null);
    }
    // Invariant: accepted 0-RTT is not counted as handshake data. After the
    // handshake completes, the early-data RecordLayer must have been closed
    // by sending EndOfEarlyData (which is the only 0-RTT-related message that
    // enters the handshake transcript). The actual early-data bytes are not
    // handshake data and must not be promoted to application traffic.
    // RFC 8446 §4.2.10, §4.5.
    if (hs.server_accepted_early_data and hs.state == .connected) {
        try testing.expect(hs.early_tx == null);
    }
}

test "fuzz: 0-RTT client state machine handles arbitrary inbound records" {
    // Valid HRR seed: selects secp256r1, which the ClientHello offered in
    // supported_groups but omitted from key_share. This exercises the HRR
    // path where the early-data offer must be invalidated (RFC 8446 §4.1.4).
    var hrr_msg_buf: [128]u8 = undefined;
    const hrr_msg = try server_hello.encodeHelloRetryRequest(
        &hrr_msg_buf,
        &.{},
        .aes_128_gcm_sha256,
        .secp256r1,
    );
    var hrr_record: [128]u8 = undefined;
    const hrr_hdr: frame.Header = .init(.handshake, @intCast(hrr_msg.len));
    hrr_hdr.write(hrr_record[0..frame.header_len]);
    @memcpy(hrr_record[frame.header_len..][0..hrr_msg.len], hrr_msg);
    const hrr_seed = hrr_record[0 .. frame.header_len + hrr_msg.len];

    try fuzz_compat.fuzzBytes(fuzzZeroRttClient, {}, .{
        .corpus = &.{
            &.{},
            hrr_seed,
        },
    });
}

// ----------------------------------------------------------------------------
// HelloRetryRequest client-side tests — RFC 8446 §4.1.4, §4.4.1
// ----------------------------------------------------------------------------

// Helper: encode an HRR handshake message for testing.
fn encodeHrrForTest(
    out: []u8,
    session_id: []const u8,
    suite: CipherSuite,
    group: NamedGroup,
) ![]const u8 {
    return server_hello.encodeHelloRetryRequest(out, session_id, suite, group);
}

const ExtensionInfoForTest = struct {
    offset: usize,
    extensions_len_offset: usize,
};

fn findClientHelloExtensionForTest(msg: []const u8, ext_type: u16) !ExtensionInfoForTest {
    var pos: usize = 4 + 2 + 32;
    const sid_len = msg[pos];
    pos += 1 + sid_len;
    const cipher_suites_len = memx.readInt(u16, msg[pos..][0..2]);
    pos += 2 + cipher_suites_len;
    const compression_methods_len = msg[pos];
    pos += 1 + compression_methods_len;
    const extensions_len_offset = pos;
    const extensions_len = memx.readInt(u16, msg[pos..][0..2]);
    pos += 2;
    const extensions_end = pos + extensions_len;
    while (pos < extensions_end) {
        const found_type = memx.readInt(u16, msg[pos..][0..2]);
        const ext_len = memx.readInt(u16, msg[pos + 2 ..][0..2]);
        if (found_type == ext_type) return .{
            .offset = pos,
            .extensions_len_offset = extensions_len_offset,
        };
        pos += 4 + ext_len;
    }
    return error.MissingExtension;
}

fn removeP256KeyShareForTest(buf: []u8, len: usize) ![]u8 {
    const key_share = try findClientHelloExtensionForTest(buf[0..len], 0x0033);
    const offset = key_share.offset;
    const p256_entry_len = 2 + 2 + p256.public_length;
    const x25519_entry_len = 2 + 2 + x25519.public_length;
    const p256_offset = offset + 4 + 2 + x25519_entry_len;

    @memmove(buf[p256_offset .. len - p256_entry_len], buf[p256_offset + p256_entry_len .. len]);
    const new_len = len - p256_entry_len;

    const body_len = memx.readInt(u24, buf[1..4]);
    memx.writeInt(u24, buf[1..4], body_len - p256_entry_len);
    const extensions_len = memx.readInt(u16, buf[key_share.extensions_len_offset..][0..2]);
    memx.writeInt(
        u16,
        buf[key_share.extensions_len_offset..][0..2],
        extensions_len - p256_entry_len,
    );
    const key_share_ext_len = memx.readInt(u16, buf[offset + 2 ..][0..2]);
    memx.writeInt(u16, buf[offset + 2 ..][0..2], key_share_ext_len - p256_entry_len);
    const shares_len = memx.readInt(u16, buf[offset + 4 ..][0..2]);
    memx.writeInt(u16, buf[offset + 4 ..][0..2], shares_len - p256_entry_len);
    return buf[0..new_len];
}

/// ClientHello1 without the P-256 share, so an HRR selecting secp256r1 is legal.
/// An approved-only build carries P-256 and nothing else, so there is no second
/// group for the HRR to select; the tests that use this skip there.
fn encodeClientHelloMissingP256ShareForTest(out: []u8, hs: *const ClientHandshake) ![]u8 {
    if (comptime !root.capabilities.supportsGroup(.client, .x25519)) return error.SkipZigTest;
    const full = try client_hello.encode(out, .{
        .random = hs.random,
        .public_key = hs.keypairs.x25519.public_key,
        .public_key_p256 = hs.keypairs.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    return removeP256KeyShareForTest(out, full.len);
}

fn hrrTestKeyPairs() !KeyPairs {
    return .initWithP256(
        rfc8448_client_keypair,
        try p256.KeyPair.generateDeterministic(p256_client_seed),
    );
}

// RFC 8446 §4.2.8 — HRR selected_group must not be a group that already had a
// KeyShareEntry in ClientHello1.
test "processHelloRetryRequest: rejects already-offered key_share group" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = hs.keypairs.x25519.public_key,
        .public_key_p256 = hs.keypairs.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    // The first flight carries X25519 by default and P-256 in an approved-only
    // build; either way the selected group is one the client already offered.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    const offered_group: NamedGroup = if (offers_x25519) .x25519 else .secp256r1;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, offered_group);

    var out: [512]u8 = undefined;
    try testing.expectError(error.IllegalParameter, hs.processHelloRetryRequest(hrr, &out));
}

// RFC 8446 §4.1.4 — a valid HRR for secp256r1 produces ClientHello2 with only
// the secp256r1 key_share.
test "processHelloRetryRequest: secp256r1 selected produces ClientHello2" {
    const client_p256 = try p256.KeyPair.generateDeterministic(p256_client_seed);
    var hs: ClientHandshake = .init(.{
        .keypairs = .initWithP256(rfc8448_client_keypair, client_p256),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(hrr, &out)).?;
    try testing.expectEqual(.wait_sh, hs.state);
    try testing.expectEqual(NamedGroup.secp256r1, hs.retry_selected_group.?);

    const parsed = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expectEqual(@as(?x25519.PublicKey, null), parsed.public_key);
    try testing.expectEqualSlices(u8, &client_p256.public_key.data, &parsed.public_key_p256.?.data);
}

// RFC 8446 §4.4.1 — the transcript after HRR is:
//   Hash(message_hash || 00 00 Hash.length || Hash(ClientHello1) || HRR || CH2)
// Verify the collapse by computing the expected transcript independently.
test "processHelloRetryRequest: transcript collapse matches §4.4.1" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    // Compute Hash(ClientHello1) independently for comparison.
    var ch1_hash: [32]u8 = undefined;
    Sha256.hash(ch, &ch1_hash, .{});

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(hrr, &out)).?;

    // Independently compute the expected transcript: synthetic || HRR || CH2.
    var expected: Sha256 = .init(.{});
    const synthetic = transcript_util.messageHashSynthetic(32, ch1_hash);
    expected.update(&synthetic);
    expected.update(hrr);
    expected.update(ch2_record[frame.header_len..]);

    const actual = hs.suite.sha256.transcript.peek();
    const expected_hash = expected.peek();
    try testing.expectEqualSlices(u8, &expected_hash, &actual);
}

// RFC 8446 §4.1.2 — ClientHello2 may remove a PSK that is incompatible with
// the cipher suite selected by HelloRetryRequest.
test "processHelloRetryRequest: removes PSK with incompatible hash" {
    const group: NamedGroup = .x25519_mlkem768;
    if (!capabilities.supportsHybridGroup(.client, group)) return error.SkipZigTest;

    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &.{group}, .initial_key_share = null },
    });
    defer hs.deinit();
    var ticket: SessionTicket = .init(0, 0, .aes_256_gcm_sha384, null);
    ticket.identity.appendSliceAssumeCapacity(&.{0x01});
    ticket.psk.appendSliceAssumeCapacity(&(@as([48]u8, @splat(0x42))));

    var ch1_out: [4096]u8 = undefined;
    _ = try hs.startWithPsk(&ticket, &ch1_out, false);
    hs.completeWrite();

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, group);
    var ch2_out: [4096]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(hrr, &ch2_out)).?;
    const parsed = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expect(parsed.psk_ext == null);
    try testing.expect(hs.offered_psk == null);
}

// RFC 8446 §4.1.4 — a second HelloRetryRequest is illegal; the client must
// abort with unexpected_message.
test "processHelloRetryRequest: rejects second HRR" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    _ = try hs.processHelloRetryRequest(hrr, &out);

    // Feed a second HRR — must be rejected.
    try testing.expectError(
        error.UnexpectedMessage,
        hs.processHelloRetryRequest(hrr, &out),
    );
}

// RFC 8446 §4.1.4 — HRR selected_group must be one the client offered.
test "processHelloRetryRequest: rejects unoffered selected_group" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    // secp384r1 is not offered by the client (only X25519 and secp256r1).
    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp384r1);

    var out: [512]u8 = undefined;
    try testing.expectError(
        error.UnsupportedKeyShareGroup,
        hs.processHelloRetryRequest(hrr, &out),
    );
}

// RFC 8446 §4.1.3 — after HRR, the ServerHello cipher suite must match the HRR.
test "processServerHello: post-HRR rejects mismatched cipher suite" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    _ = try hs.processHelloRetryRequest(hrr, &out);

    // ServerHello with a different cipher suite (SHA-384) must be rejected.
    var sh_buf: [192]u8 = undefined;
    const sh = try server_hello.encode(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_256_gcm_sha384,
        .zero,
    );
    try testing.expectError(error.IllegalParameter, hs.processServerHello(sh));
}

// RFC 8446 §4.1.3 — after HRR, the ServerHello key_share group must match the
// HRR selected_group.
test "processServerHello: post-HRR rejects mismatched key_share group" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    // HRR selects secp256r1.
    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    _ = try hs.processHelloRetryRequest(hrr, &out);

    // ServerHello with X25519 key_share (mismatched group) must be rejected.
    var sh_buf: [128]u8 = undefined;
    const sh = try server_hello.encode(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        .init(@splat(0xcd)),
    );
    try testing.expectError(error.IllegalParameter, hs.processServerHello(sh));
}

// RFC 8446 §4.1.3, §4.1.4 — after HRR for secp256r1, the real ServerHello with
// matching cipher suite and secp256r1 key_share is accepted and derives keys.
test "processServerHello: post-HRR accepts matching ServerHello" {
    const server_p256 = try p256.KeyPair.generateDeterministic(p256_server_seed);
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);

    var out: [512]u8 = undefined;
    _ = try hs.processHelloRetryRequest(hrr, &out);

    // Real ServerHello with secp256r1 key_share and the same cipher suite.
    var sh_buf: [192]u8 = undefined;
    // A group the client did not offer: X25519 in an approved-only build,
    // P-256 in the default one.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    var server_ks: server_hello.KeyShare = if (offers_x25519)
        .{ .secp256r1 = server_p256.public_key }
    else
        .{ .x25519 = x25519.PublicKey.init(@splat(0x11)) };
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &server_ks,
    );
    try hs.processServerHello(sh);
    try testing.expectEqual(.wait_ee, hs.state);
}

// RFC 8446 §4.1.4 — handleRecord with an HRR record returns ClientHello2 as
// a .write event, and the client stays in wait_sh.
test "handleRecord: HRR returns ClientHello2 as write event" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    var hrr_buf: [128]u8 = undefined;
    const hrr = try encodeHrrForTest(&hrr_buf, &.{}, .aes_128_gcm_sha256, .secp256r1);
    // Wrap HRR in a plaintext handshake record.
    var hrr_record: [192]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(hrr.len));
    header.write(hrr_record[0..frame.header_len]);
    @memcpy(hrr_record[frame.header_len..][0..hrr.len], hrr);

    var out: [512]u8 = undefined;
    const ev = try hs.handleRecord(hrr_record[0 .. frame.header_len + hrr.len], &out);
    const ch2_record = switch (ev) {
        .write => |bytes| bytes,
        else => {
            try testing.expectEqual(.write, @as(std.meta.Tag(Event), ev));
            unreachable;
        },
    };
    try testing.expectEqual(@as(u8, 0x16), ch2_record[0]);
    const ch2_header = try frame.parseHeader(ch2_record);
    try testing.expectEqual(frame.ContentType.handshake, ch2_header.content_type);
    try testing.expectEqual(ch2_record.len - frame.header_len, ch2_header.length());
    try testing.expectEqual(
        @backingInt(HandshakeType.client_hello),
        ch2_record[frame.header_len],
    );
    try testing.expectEqual(.wait_sh, hs.state);
    try testing.expectEqual(NamedGroup.secp256r1, hs.retry_selected_group.?);
}

// RFC 8446 §4.1.4 — a normal ServerHello (non-HRR) is not affected by the HRR
// fast-path check. processHelloRetryRequest returns null for non-HRR messages.
test "processHelloRetryRequest: returns null for normal ServerHello" {
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    hs.injectClientHello(&rfc8448_client_hello);

    var out: [512]u8 = undefined;
    const result = try hs.processHelloRetryRequest(&rfc8448_server_hello, &out);
    try testing.expectEqual(@as(?[]const u8, null), result);
    try testing.expectEqual(@as(?NamedGroup, null), hs.retry_selected_group);
}

// RFC 8446 §4.2.2 — HRR with a cookie produces ClientHello2 that echoes the
// cookie verbatim in the cookie extension.
test "processHelloRetryRequest: HRR with cookie echoes cookie in CH2" {
    var hs: ClientHandshake = .init(.{
        .keypairs = try hrrTestKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    // Build an HRR with a cookie by hand: encode a normal HRR then inject a
    // cookie extension into the extensions block.
    var hrr_buf: [256]u8 = undefined;
    const hrr_base = try server_hello.encodeHelloRetryRequest(
        &hrr_buf,
        &.{},
        .aes_128_gcm_sha256,
        .secp256r1,
    );
    // The HRR extensions are: key_share (6 bytes) + supported_versions (6 bytes) = 12.
    // Append a cookie extension (4-byte header + 2-byte cookie_len + cookie bytes).
    const cookie = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const cookie_ext = [_]u8{ 0x00, 0x2c } ++ // cookie extension type
        [_]u8{ 0x00, @intCast(2 + cookie.len) } ++ // extension_data length
        [_]u8{ 0x00, @intCast(cookie.len) } ++ // cookie vector length
        cookie;

    // We need to rewrite the HRR to include the cookie extension. The easiest
    // way is to rebuild it: copy the base HRR, insert the cookie ext before the
    // last 6 bytes (supported_versions), and fix the lengths.
    var hrr_with_cookie: [256]u8 = undefined;
    const base_len = hrr_base.len;
    const cookie_ext_len = cookie_ext.len;
    // The last 6 bytes are supported_versions; insert cookie before them.
    const sv_offset = base_len - 6;
    @memcpy(hrr_with_cookie[0..sv_offset], hrr_base[0..sv_offset]);
    @memcpy(hrr_with_cookie[sv_offset..][0..cookie_ext_len], &cookie_ext);
    @memcpy(hrr_with_cookie[sv_offset + cookie_ext_len ..][0..6], hrr_base[sv_offset..base_len]);
    const new_total = base_len + cookie_ext_len;
    // Fix the handshake body length (bytes 1..4, u24).
    const new_body_len: u24 = @intCast(new_total - 4);
    hrr_with_cookie[1] = @intCast(new_body_len >> 16);
    hrr_with_cookie[2] = @intCast((new_body_len >> 8) & 0xff);
    hrr_with_cookie[3] = @intCast(new_body_len & 0xff);
    // Fix the extensions_len (u16 at offset 42: 4+2+32+1+2+1 = 42).
    const old_ext_len = memx.readInt(u16, hrr_with_cookie[42..][0..2]);
    memx.writeInt(
        u16,
        hrr_with_cookie[42..][0..2],
        old_ext_len + @as(u16, @intCast(cookie_ext_len)),
    );

    var out: [512]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(
        hrr_with_cookie[0..new_total],
        &out,
    )).?;
    try testing.expectEqual(.wait_sh, hs.state);
    const ch2 = ch2_record[frame.header_len..];

    // Verify CH2 contains the cookie extension by searching for the cookie
    // extension type (0x002c) followed by the cookie bytes.
    var found_cookie = false;
    var i: usize = 0;
    while (i + 6 < ch2.len) : (i += 1) {
        if (ch2[i] == 0x00 and ch2[i + 1] == 0x2c) {
            const ext_data_len = memx.readInt(u16, ch2[i + 2 ..][0..2]);
            if (ext_data_len == 2 + cookie.len) {
                const cookie_len = memx.readInt(u16, ch2[i + 4 ..][0..2]);
                if (cookie_len == cookie.len and
                    mem.eql(u8, ch2[i + 6 ..][0..cookie.len], &cookie))
                {
                    found_cookie = true;
                    break;
                }
            }
        }
    }
    try testing.expect(found_cookie);
}

// #81 — buffers lent to the engine belong to the caller, including the decision
// to clear them. `deinit` wipes the secrets it holds inline (see the KeyPairs
// and Suite secureZero tests; it cannot be asserted through `deinit` itself,
// which ends in `self.* = undefined`) and must not reach into lent memory.
// A future change that "helpfully" zeroes caller storage breaks this.
test "deinit leaves caller-owned buffers to the caller" {
    var reassembly: [recommended_handshake_storage]u8 = @splat(0xc7);
    var retained: [recommended_handshake_storage]u8 = @splat(0xd8);

    var hs: ClientHandshake = .init(try testConfig(.generate()));
    hs.useHandshakeBuffer(&reassembly);
    hs.usePeerCertificateBuffer(&retained);
    hs.deinit();

    try testing.expect(mem.allEqual(u8, &reassembly, 0xc7));
    try testing.expect(mem.allEqual(u8, &retained, 0xd8));
}

/// Build an HRR with a cookie extension by hand: encode a normal HRR, insert
/// the cookie extension before the trailing supported_versions extension, and
/// fix the enclosing lengths. RFC 8446 §4.1.4, §4.2.2.
fn encodeHrrWithCookieForTest(
    out: []u8,
    suite: CipherSuite,
    group: NamedGroup,
    cookie: []const u8,
) ![]const u8 {
    var base_buf: [128]u8 = undefined;
    const base = try server_hello.encodeHelloRetryRequest(&base_buf, &.{}, suite, group);
    // The HRR extensions are key_share (6 bytes) + supported_versions (6
    // bytes); the cookie extension goes before supported_versions.
    const cookie_ext_len = 4 + 2 + cookie.len;
    const sv_offset = base.len - 6;
    const total = base.len + cookie_ext_len;
    if (out.len < total) return error.BufferTooShort;
    @memcpy(out[0..sv_offset], base[0..sv_offset]);
    memx.writeInt(u16, out[sv_offset..][0..2], 0x002c); // cookie extension
    memx.writeInt(u16, out[sv_offset + 2 ..][0..2], @intCast(2 + cookie.len));
    memx.writeInt(u16, out[sv_offset + 4 ..][0..2], @intCast(cookie.len));
    @memcpy(out[sv_offset + 6 ..][0..cookie.len], cookie);
    @memcpy(out[sv_offset + cookie_ext_len ..][0..6], base[sv_offset..]);
    // Fix the handshake body length (bytes 1..4, u24) and extensions_len
    // (u16 at offset 42: 4+2+32+1+2+1).
    memx.writeInt(u24, out[1..4], @intCast(total - 4));
    const old_ext_len = memx.readInt(u16, out[42..][0..2]);
    memx.writeInt(u16, out[42..][0..2], old_ext_len + @as(u16, @intCast(cookie_ext_len)));
    return out[0..total];
}

// RFC 8446 §4.1.3 — #158: a ServerHello that fails a post-collapse check
// (all-zero X25519 key_share -> IdentityElement) must leave the client in its
// exact pre-message wait_sh state; a following valid ServerHello is processed
// under the original invariants and reaches wait_ee. The pre-fix code left
// the transcript union collapsed, so the second ServerHello read the
// inactive .buffering arm (ReleaseSafe panic, ReleaseFast UB).
test "processServerHello: failed key exchange rolls back the transcript union" {
    try skipOutsideDefaultFirstFlight();
    var hs: ClientHandshake = .init(try testConfig(rfc8448_client_keypair));
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = hs.keypairs.x25519.public_key,
        .public_key_p256 = hs.keypairs.p256.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    hs.injectClientHello(ch);

    var bad_buf: [256]u8 = undefined;
    // A share for the advertised group with an all-zero key, which fails the
    // key-exchange step rather than the group check.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    var zero_share: server_hello.KeyShare = if (offers_x25519)
        .{ .x25519 = .zero }
    else
        .{ .secp256r1 = p256.PublicKey.init(@splat(0)) };
    const bad_sh = try server_hello.encodeWithKeyShare(
        &bad_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &zero_share,
    );
    try testing.expectError(error.IdentityElement, hs.processServerHello(bad_sh));
    try testing.expectEqual(.wait_sh, hs.state);
    try testing.expect(std.meta.activeTag(hs.suite) == .buffering);

    var good_buf: [256]u8 = undefined;
    const server_keypair = x25519.KeyPair.generate();
    var good_share: server_hello.KeyShare = serverShareForTest(server_keypair);
    const good_sh = try server_hello.encodeWithKeyShare(
        &good_buf,
        @splat(0xab),
        &.{},
        .aes_128_gcm_sha256,
        &good_share,
    );
    try hs.processServerHello(good_sh);
    try testing.expectEqual(.wait_ee, hs.state);
    try testing.expectEqual(CipherSuite.aes_128_gcm_sha256, hs.cipherSuite());
}

// RFC 8446 §4.1.4, §4.2.2 — #158: an HRR whose cookie makes ClientHello2
// exceed the caller's out slice returns BufferTooShort and leaves the client
// in its exact pre-HRR state (suite still buffering, retry_selected_group
// unset); retrying the same HRR with a full-size buffer succeeds and emits a
// valid ClientHello2. The pre-fix code collapsed the transcript union before
// the length check, so the retry read the inactive .buffering arm.
test "processHelloRetryRequest: BufferTooShort rolls back; retry succeeds" {
    const client_p256 = try p256.KeyPair.generateDeterministic(p256_client_seed);
    var hs: ClientHandshake = .init(.{
        .keypairs = .initWithP256(rfc8448_client_keypair, client_p256),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer hs.deinit();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloMissingP256ShareForTest(&ch_buf, &hs);
    hs.injectClientHello(ch);

    const cookie: [2000]u8 = @splat(0xc0);
    var hrr_buf: [4096]u8 = undefined;
    const hrr = try encodeHrrWithCookieForTest(
        &hrr_buf,
        .aes_128_gcm_sha256,
        .secp256r1,
        &cookie,
    );

    var short_out: [1024]u8 = undefined;
    try testing.expectError(
        error.BufferTooShort,
        hs.processHelloRetryRequest(hrr, &short_out),
    );
    try testing.expectEqual(.wait_sh, hs.state);
    try testing.expect(std.meta.activeTag(hs.suite) == .buffering);
    try testing.expectEqual(@as(?NamedGroup, null), hs.retry_selected_group);

    var full_out: [8192]u8 = undefined;
    const ch2_record = (try hs.processHelloRetryRequest(hrr, &full_out)).?;
    try testing.expectEqual(.wait_sh, hs.state);
    try testing.expectEqual(NamedGroup.secp256r1, hs.retry_selected_group.?);
    const parsed = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expectEqual(@as(?x25519.PublicKey, null), parsed.public_key);
    try testing.expectEqualSlices(u8, &client_p256.public_key.data, &parsed.public_key_p256.?.data);
}

// RFC 8446 §4.2.10 — #162: when the server accepts early_data, the negotiated
// cipher suite MUST equal the ticket's (full suite identity, not just the
// HKDF hash). A chacha20_poly1305_sha256 ServerHello against an
// aes_128_gcm_sha256 ticket passes the hash check but must abort with
// illegal_parameter once EncryptedExtensions accepts the early data.
test "EncryptedExtensions: rejects accepted 0-RTT under a different same-hash suite" {
    try skipOutsideDefaultFirstFlight();
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{});
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        x25519.KeyPair.generate(),
        .selected,
        .chacha20_poly1305_sha256,
    );

    try testing.expectError(
        error.IllegalParameter,
        hs.processFlight(&accepted_early_data_ee, hs.policy),
    );
    try testing.expect(!hs.server_accepted_early_data);
}

// RFC 8446 §4.2.10 — #162: when the server accepts early_data, the selected
// ALPN protocol MUST equal the ALPN of the session that issued the ticket
// (both absent counts as equal; exactly one absent is a mismatch). A server
// whose ALPN preference drifted from h2 to http/1.1 during the ticket
// lifetime must decline early data, not accept it.
test "EncryptedExtensions: rejects accepted 0-RTT under a mismatched ALPN" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.alpn_protocol.appendSliceAssumeCapacity("h2");

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{ "h2", "http/1.1" });
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        x25519.KeyPair.generate(),
        .selected,
        .aes_128_gcm_sha256,
    );

    // EE: alpn=http/1.1 + early_data.
    const ee_alpn_mismatch = [_]u8{
        0x08, 0x00, 0x00, 0x15, 0x00, 0x13,
        0x00, 0x10, 0x00, 0x0b, 0x00, 0x09,
        0x08, 'h',  't',  't',  'p',  '/',
        '1',  '.',  '1',  0x00, 0x2a, 0x00,
        0x00,
    };
    try testing.expectError(
        error.IllegalParameter,
        hs.processFlight(&ee_alpn_mismatch, hs.policy),
    );
    try testing.expect(!hs.server_accepted_early_data);
}

// RFC 8446 §4.2.10 — #162: with matching cipher suite and ALPN, accepted
// early_data is reported normally.
test "EncryptedExtensions: accepts 0-RTT when suite and ALPN match the ticket" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{0x01};
    var ticket: SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);
    ticket.alpn_protocol.appendSliceAssumeCapacity("h2");

    var hs = try setupZeroRttClientForFuzz(&ticket, &.{"h2"});
    defer hs.deinit();
    try advanceZeroRttClientToEe(
        &hs,
        x25519.KeyPair.generate(),
        .selected,
        .aes_128_gcm_sha256,
    );

    // EE: alpn=h2 + early_data.
    const ee_alpn_match = [_]u8{
        0x08, 0x00, 0x00, 0x0f, 0x00, 0x0d,
        0x00, 0x10, 0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',  0x00, 0x2a, 0x00,
        0x00,
    };
    try hs.processFlight(&ee_alpn_match, hs.policy);
    try testing.expect(hs.server_accepted_early_data);
    try testing.expectEqualStrings("h2", hs.selectedAlpnProtocol().?);
}
