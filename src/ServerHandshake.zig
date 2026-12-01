//! TLS 1.3 server handshake state machine.
//!
//! Parses ClientHello, emits ServerHello, sends an authenticated encrypted
//! flight (EncryptedExtensions / Certificate / CertificateVerify / Finished),
//! verifies the client Finished, and handles application data and post-handshake
//! KeyUpdate. No allocations, no I/O.
const std = @import("std");
const assert = std.debug.assert;
const Sha256 = backend.sha2.Sha256;
const Sha384 = backend.sha2.Sha384;
const mem = std.mem;
const testing = std.testing;

const aead = @import("aead.zig");
const alert = @import("alert.zig");
const traffic_secrets = @import("traffic_secrets.zig");
const extension_type = @import("extension_type.zig");
const wiremod = @import("wire.zig");
const stdx = @import("stdx");
const buffer = stdx.buffer;
const certificate = @import("certificate.zig");
const Certificate = @import("certificate_parser.zig");
const CertificateChain = @import("certificate_chain.zig").CertificateChain;
const certificate_request = @import("certificate_request.zig");
const client_hello = @import("client_hello.zig");
const ClientHandshake = @import("ClientHandshake.zig");
const capabilities = @import("capabilities.zig");
const backend = @import("crypto");
const default_supported_suites = capabilities.current.cipher_suites;
const encrypted_extensions = @import("encrypted_extensions.zig");
const finished = @import("finished.zig");
const frame = @import("frame.zig");
pub const max_out_len = frame.max_wire_record_len;
pub const OutBuffer = frame.OutBuffer;
/// Single caller-owned buffer for prepared authenticated server flights. The
/// handshake plaintext is staged inside the TLS record payload region, then
/// encrypted in place into the same backing storage.
pub const FlightBuffer = OutBuffer;
const fuzz_compat = @import("fuzz_compat.zig");
const handshake = @import("handshake.zig");
const HandshakeReader = handshake.Reader;
const HandshakeType = handshake.Type;
pub const KeyUpdateRequest = handshake.KeyUpdateRequest;
const max_post_handshake_messages = handshake.max_post_handshake_messages;
const HashArm = @import("suite_state.zig").HashArm;
const hkdf = @import("hkdf.zig");
const PskKind = hkdf.PskKind;
const memx = @import("memx.zig");
const NewSessionTicket = @import("NewSessionTicket.zig");
const NamedGroup = @import("kex.zig").NamedGroup;
const ec_kex = @import("ec_kex.zig");
const p256 = ec_kex.p256;
const handshake_key_pairs = @import("handshake_key_pairs.zig");
const p384 = ec_kex.p384;
const PendingWrite = @import("pending_write.zig").PendingWrite;
const RecordLayer = @import("RecordLayer.zig");
const EstablishedSession = @import("EstablishedSession.zig");
const root = @import("root.zig");
const CipherSuite = root.CipherSuite;
const Random = root.Random;
const server_hello = @import("server_hello.zig");
const signature = @import("signature.zig");
const SignatureScheme = @import("signature_scheme.zig").SignatureScheme;
pub const SignError = signature.SignError;
pub const Signer = signature.Signer;

/// Caller-provided PSK lookup for resumption or an external PSK (RFC 8446
/// §4.2.11). The server calls `lookup` for each offered identity. A non-null
/// result carries the PSK, its provision source, and the cipher suite whose
/// hash derives the binder. Caller-owned: tls stores no heap state.
///
/// `lookup` may be called repeatedly for the same identity within one
/// handshake: once during ClientHello PSK selection, again when a
/// HelloRetryRequest must retain the offered identities for §4.1.2
/// continuity, and once more for ClientHello2 selection. Implementations
/// must be side-effect-free and return a consistent entry (or consistent
/// null) for the same identity.
// ast-grep-ignore: public-struct-field-default -- existing literals remain resumption entries
pub const PskEntry = struct {
    psk: []const u8,
    cipher_suite: CipherSuite,
    /// Provision source for the RFC 8446 §7.1 binder label. `PskEntry.init`
    /// returns `.resumption`. Set `.external` for an out-of-band PSK.
    kind: PskKind = .resumption,
    /// max_early_data_size from the ticket's early_data extension, or null if
    /// the ticket does not permit 0-RTT. Setting it opts this entry into
    /// 0-RTT acceptance; the engine then enforces RFC 8446 §4.2.10: the
    /// identity must be the first offered, `cipher_suite` must equal the
    /// negotiated suite exactly, and `alpn` must equal the selected ALPN.
    /// The server rejects early data exceeding this limit. Ticket-age and
    /// anti-replay policy remain the embedder's obligation. RFC 8446
    /// §4.2.10, §4.6.1.
    max_early_data_size: ?u32,
    /// ALPN protocol selected on the connection that issued the ticket, or
    /// null if none was negotiated. Compared against the new connection's
    /// selected ALPN before 0-RTT is accepted (RFC 8446 §4.2.10): both
    /// absent counts as equal, exactly one absent does not.
    alpn: ?[]const u8,

    /// A resumption entry that permits no 0-RTT and binds no ALPN.
    pub fn init(psk: []const u8, cipher_suite: CipherSuite) PskEntry {
        return .{
            .psk = psk,
            .cipher_suite = cipher_suite,
            .kind = .resumption,
            .max_early_data_size = null,
            .alpn = null,
        };
    }
};
pub const PskLookup = struct {
    context: *anyopaque,
    lookup: *const fn (context: *anyopaque, identity: []const u8) ?PskEntry,
};

/// Prepared caller-owned PSK material for one NewSessionTicket. Use it to build
/// the opaque identity, commit stateful storage after the record is written,
/// then erase it with `secureZero`. Only one ticket may be prepared at a time.
pub const TicketPsk = struct {
    /// HKDF-Expand-Label output. Capacity covers SHA-384.
    psk: buffer.Array(u8, 48),
    /// Cipher suite whose hash derived this PSK. Preserve it in `PskEntry`.
    cipher_suite: CipherSuite,
    /// Engine-assigned per-connection nonce. Pass this object unchanged to
    /// `sendNewSessionTicket`; the wire method serializes the nonce itself.
    ticket_nonce: [1]u8,

    /// A ticket with an empty PSK slot and the given suite and nonce.
    pub fn init(cipher_suite: CipherSuite, ticket_nonce: [1]u8) TicketPsk {
        return .{
            .psk = .empty,
            .cipher_suite = cipher_suite,
            .ticket_nonce = ticket_nonce,
        };
    }

    pub fn secureZero(self: *TicketPsk) void {
        std.crypto.secureZero(u8, mem.asBytes(self));
    }
};

/// Caller-owned NewSessionTicket policy and opaque identity.
pub const TicketParams = struct {
    /// Lifetime in seconds. RFC 8446 caps this at seven days; zero is valid.
    ticket_lifetime: u32,
    /// A fresh, securely generated random value for this ticket.
    ticket_age_add: u32,
    /// Database lookup key or caller-encrypted/authenticated stateless value.
    /// Must be non-empty and no longer than `max_ticket_identity_len`.
    ticket: []const u8,
};

/// Default decline-skip budget: the RFC 8446 §5.2 maximum TLSCiphertext
/// payload (2^14 + 256), which covers one full maximum-size early-data
/// record's wire payload (2^14 plaintext + 1 content-type byte + 16 tag
/// bytes = 16401).
const default_early_data_skip_limit: u32 = frame.max_ciphertext_len;

const PskSelection = struct {
    entry: PskEntry,
    identity_index: usize,
};
const transcript_util = @import("transcript.zig");
const x25519 = @import("x25519.zig");
const hybrid_kex = @import("hybrid_kex.zig");

const HandshakeBuffer = buffer.Slice(u8);
// Bounds a reassembled client-flight plaintext (Certificate [+ CertificateVerify]
// + Finished) during wait_client_finished. The no-client-auth flight is just
// Finished (52 bytes), but with client auth the flight carries the client
// certificate chain and CertificateVerify too, so size for a full record
// plaintext. RFC 8446 §5.2.
const FinishedFragmentBuffer = buffer.Array(u8, frame.max_plaintext_len);
const KeyUpdateFragmentBuffer = buffer.Array(u8, handshake.key_update_total_len);

/// Upper bound on a client leaf public key we retain for CertificateVerify
/// verification. Covers RSA-4096 (~525-byte DER) with margin.
const max_client_leaf_pub_key = 1024;
const ClientLeafPubKeyBuffer = buffer.Array(u8, max_client_leaf_pub_key);
const ServerHandshake = @This();

pub const State = enum {
    wait_ch,
    wait_client_finished,
    connected,
    /// Consumed by `extractEstablished`: the extracted EstablishedSession owns
    /// the traffic record layers and their backend contexts. This engine must
    /// not use them again; `deinit` remains safe and wipes the duplicated
    /// secret bytes still stored here.
    extracted,
};

/// RFC 8446 §4.2.10 — disposition of records arriving after this server
/// declined the client's early_data offer. 0-RTT records already in flight
/// are protected under the client_early_traffic_secret, which a declining
/// server does not hold, so they are skipped, bounded by
/// `early_data_skip_limit`:
pub const EarlyDataSkip = enum {
    /// Not skipping: the client offered no early_data, 0-RTT was accepted
    /// (early_rx installed), or the skip window has already closed.
    off,
    /// 1-RTT decline (regular response): the client's second flight is
    /// pending in wait_client_finished. Trial-deprotect each
    /// application_data record with the handshake traffic key, discard
    /// failures, and treat the first success as the start of the second
    /// flight.
    trial_decrypt,
    /// HelloRetryRequest decline: ClientHello2 is pending in wait_ch. The
    /// server holds no key that can deprotect in-flight 0-RTT records, so
    /// skip records with an outer content type of application_data. The
    /// first ClientHello record (ClientHello2) closes the window.
    await_client_hello2,
};

const TicketNonceState = union(enum) {
    next: u8,
    prepared: u8,
};

const TicketCompatibility = enum {
    unavailable,
    psk_dhe_ke,
};

const TxOwner = enum {
    userspace,
    kernel,
};

const max_new_session_tickets = handshake.max_post_handshake_new_session_tickets;
pub const max_ticket_identity_len = 256;

const RetryClientHelloDigest = [Sha256.digest_length]u8;

/// Fixed capacity of ClientHello1 PSK identities retained across a
/// HelloRetryRequest. Real clients offer a handful of tickets; a
/// ClientHello1 that needs a retry but offers more identities than this is
/// rejected up front with TooManyPskIdentities — an explicit, documented
/// admission bound rather than a silent claim of support beyond it.
const max_retry_psk_identities = 8;

/// 128-bit fingerprint of a ClientHello1 PSK identity (truncated SHA-256).
/// Fingerprints, not identity bytes, are retained: identities are
/// peer-controlled and may reach 64 KiB each, while the engine holds no heap
/// state. A 128-bit truncation keeps a substitution that survives continuity
/// matching a 2^64 birthday search, and a forged identity still has to pass
/// its own binder to be selected.
const RetryPskFingerprint = [16]u8;

/// Whether ClientHello2 may drop a ClientHello1 PSK identity, decided at
/// HelloRetryRequest time from what the server can prove. RFC 8446 §4.1.2
/// permits removing only PSKs incompatible with the cipher suite the server
/// indicated, and the server can determine a PSK's hash two ways: an
/// identity its own PskLookup resolves carries the hash of the entry's
/// cipher suite, and any identity's binder length is the hash output of its
/// PSK's cipher suite (§4.2.11.2: the binder is an HMAC over the transcript
/// hash, Finished-style). An identity whose binder length does not match the
/// HRR suite's hash length claims a different hash family and may be
/// dropped; one that matches claims compatibility and must be retained.
const RetryPskRetention = enum {
    /// The lookup resolved the identity to a suite-hash-compatible PSK, or
    /// the identity is unknown but its binder length matches the HRR
    /// suite's hash output: ClientHello2 must retain it.
    must_retain,
    /// The lookup resolved the identity to a PSK hash-incompatible with the
    /// HRR cipher suite, or the binder length claims a different hash
    /// family (no binder of that length can verify under the HRR suite
    /// anyway): ClientHello2 may drop it.
    may_remove,
};

const RetryPskIdentity = struct {
    fingerprint: RetryPskFingerprint,
    retention: RetryPskRetention,
};

/// ClientHello1 pre_shared_key continuity metadata retained across a
/// HelloRetryRequest (RFC 8446 §4.1.2). Fixed capacity; no allocation.
const RetryPskCapture = union(enum) {
    /// ClientHello1 offered no pre_shared_key extension: ClientHello2 must
    /// not add one (§4.1.2 forbids extensions not present in ClientHello1).
    none,
    /// Per-identity fingerprints in offer order. ClientHello2's identities
    /// must match these in order, minus `may_remove` entries.
    identities: buffer.Array(RetryPskIdentity, max_retry_psk_identities),
};

const RetryTranscript = union(enum) {
    sha256: Sha256,
    sha384: Sha384,
};

/// Negotiated traffic-secret state (see suite_state.zig). The KeyUpdate
/// ratchet derives each next traffic key from the active arm's application
/// secrets (RFC 8446 §4.6.3, §7.2).
const Suite = @import("suite_state.zig").Suite;

const ClientKeyShare = union(enum) {
    x25519: x25519.PublicKey,
    secp256r1: p256.PublicKey,
    secp384r1: p384.PublicKey,
    /// RFC 10024 §4.1 hybrid key_share selected from the ClientHello.
    kem: client_hello.ParsedKemKeyShare,
};

const compatibility_ccs_len = frame.header_len + 1;
const handshake_header_len = 4;

/// Maximum handshake message body the server will reassemble from record
/// fragments. Two full TLS record payloads covers any realistic ClientHello.
/// RFC 8446 §5.1 permits fragmenting handshake messages across multiple records.
const ch_reassembly_body_max = frame.max_plaintext_len * 2;
/// Full handshake message (4-byte header + body). Callers provide storage
/// of at least this size via useHandshakeBuffer() for ClientHello reassembly.
pub const ch_reassembly_buffer_size = handshake_header_len + ch_reassembly_body_max;

/// Caller-owned backing for ClientHello reassembly, sized to the documented
/// minimum. Declare one as `.empty` and hand `&storage.buffer` to
/// useHandshakeBuffer().
pub const Storage = buffer.Array(u8, ch_reassembly_buffer_size);

/// Configuration for a server handshake. Required fields have no defaults.
/// Borrowed suite and ALPN slices are read during ClientHello processing;
/// reassembly storage must live until the handshake reaches wait_client_finished.
pub const KeyPairs = handshake_key_pairs.KeyPairs;

pub const ClientAuthPolicy = enum {
    none,
    optional,
    required,
};

/// Listener-wide server policy. This value contains no per-connection secrets
/// or storage, so a caller can build it once and copy it for every handshake.
/// Borrowed slices and PSK callback context must outlive each connection.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const ServerConfig = struct {
    pub const ValidationError = capabilities.HybridPolicyError || error{MissingP384KeyPair};

    /// Cipher suites offered by this server, in server preference order.
    supported_suites: []const CipherSuite = default_supported_suites,
    /// ALPN protocols supported by this server. Caller-owned.
    alpn_protocols: root.AlpnProtocols = &.{},
    /// Server-side handshake-time client certificate policy.
    client_auth: ClientAuthPolicy = .none,
    /// Trust anchors for client certificate chain validation. Required when
    /// client_auth is .optional or .required and the client sends a non-empty
    /// certificate. If null, the server rejects non-empty client certificates
    /// unless insecure_no_client_chain_anchor is set.
    client_auth_bundle: ?*const std.crypto.Certificate.Bundle = null,
    /// Test/demo opt-out from trust-anchor verification for client certs.
    /// Production servers should leave this false and provide
    /// client_auth_bundle.
    insecure_no_client_chain_anchor: bool = false,
    /// Current time in seconds since the Unix epoch for client certificate
    /// validity checks. Required when client_auth is non-none.
    client_auth_now_sec: i64 = 0,
    /// Optional caller-owned PSK lookup for session resumption (RFC 8446
    /// §4.2.11). When set, the server verifies offered PSK binders and, if one
    /// verifies, resumes with that PSK (psk_dhe_ke) instead of a full
    /// handshake. Caller-owned: tls stores no heap state.
    psk_lookup: ?PskLookup = null,
    /// RFC 10024 hybrid groups accepted by this server, in preference order.
    /// Empty keeps hybrid negotiation disabled. A listed group with no client
    /// key_share may be selected through HelloRetryRequest. Caller-owned; the
    /// slice must remain valid through any ClientHello2 processing.
    hybrid_groups: []const NamedGroup = &.{},
    /// RFC 8446 §4.2.10 — wire-byte budget for skipping already-in-flight
    /// 0-RTT records after this server declines an early_data offer, on both
    /// decline paths: the regular 1-RTT response (trial-deprotection with the
    /// handshake key while the second flight is pending) and the
    /// HelloRetryRequest response (skipping outer application_data records
    /// while ClientHello2 is pending). Each skipped record consumes its wire
    /// payload length — ciphertext plus AEAD tag, excluding the 5-byte record
    /// header — so one maximum-size early-data record consumes 16401 of the
    /// default 16640. Exhausting the budget aborts the handshake with
    /// `EarlyDataSkipLimitExceeded` (bad_record_mac). Size it above the
    /// largest total early data your tickets can put in flight; zero restores
    /// abort-on-first-failure.
    early_data_skip_limit: u32 = default_early_data_skip_limit,

    /// Validate local hybrid policy against one connection's key material.
    pub fn validate(self: *const ServerConfig, keypairs: *const KeyPairs) ValidationError!void {
        try validateHybridPolicy(self.hybrid_groups, keypairs);
    }
};

/// Inputs whose values and borrowed storage belong to exactly one connection.
// ast-grep-ignore: public-struct-field-default -- optional caller-owned buffers
pub const Config = struct {
    /// Ephemeral keypairs used for ServerHello key_share entries. X25519 and
    /// P-256 are present by default; P-384 is opt-in.
    keypairs: KeyPairs,
    /// ServerHello random field (RFC 8446 §4.1.3). Stored and used once.
    random: Random,
    /// Optional caller-owned ClientHello reassembly storage.
    reassembly: ?[]u8 = null,
    /// Optional caller-owned storage for retaining the verified client leaf
    /// certificate DER. The storage must outlive the handshake.
    client_cert_buffer: ?[]u8 = null,
    /// Extensions appended to EncryptedExtensions, verbatim. tls frames them
    /// and rejects a type it writes itself; the data is opaque. RFC 8446 §4.2.
    extra_extensions: []const extension_type.ExtraExtension = &.{},
    /// Extension types the client's ClientHello must carry. A missing one
    /// fails the handshake with `error.MissingRequiredExtension` (and
    /// `missingExtension()` names it), which the peer sees as
    /// `missing_extension` (RFC 8446 §6.2).
    required_extensions: []const u16 = &.{},
    /// Caller storage for the required extensions the client sent.
    peer_extensions: ?*encrypted_extensions.ExtensionSink = null,
    /// Optional caller-owned storage for the TLS 1.3 traffic secrets. When
    /// non-null the engine keeps them for the connection's life and
    /// `trafficSecrets()` returns them; when null they are derived, used, and
    /// wiped exactly as before, and the accessor returns `error.NotRetained`.
    /// Retention is opt-in because it lengthens the window in which keying
    /// material sits in memory. RFC 8446 §7.1.
    traffic_secrets: ?*traffic_secrets.TrafficSecrets = null,
};

pub const ConfigError = ServerConfig.ValidationError;

/// A hand-built ClientHello whose first flight carries a group this build
/// advertises: X25519 with the X25519-only encoder, P-256 in an approved-only
/// build, which does not advertise X25519.
/// The key-exchange bytes a parsed ServerHello carries, whichever group the
/// build advertised.
fn parsedShareBytes(sh: server_hello.ServerHello) []const u8 {
    return switch (sh.key_share) {
        .x25519 => |*k| &k.data,
        .secp256r1 => |*k| &k.data,
        else => unreachable,
    };
}

fn testP256KeyPair() !p256.KeyPair {
    return .generateDeterministic(.init(@splat(0x5a)));
}

fn firstFlightGroupForTest() NamedGroup {
    return if (comptime root.capabilities.supportsGroup(.client, .x25519)) .x25519 else .secp256r1;
}

fn encodeClientHelloForTest(
    buf: []u8,
    key: x25519.PublicKey,
    server_name: ?[]const u8,
    alpn: root.AlpnProtocols,
) ![]u8 {
    return client_hello.encode(buf, try clientHelloParamsForTest(key, server_name, alpn));
}

/// Params for `encodeClientHelloForTest`: whichever group this build
/// advertises carries the first flight.
fn clientHelloParamsForTest(
    key: x25519.PublicKey,
    server_name: ?[]const u8,
    alpn: root.AlpnProtocols,
) !client_hello.EncodeParams {
    if (comptime root.capabilities.supportsGroup(.client, .x25519))
        return .{
            .random = .zero,
            .public_key = key,
            .server_name = server_name,
            .alpn_protocols = alpn,
        };
    const p256_key = try testP256KeyPair();
    return .{
        .random = .zero,
        .public_key = key,
        .public_key_p256 = p256_key.public_key,
        .server_name = server_name,
        .alpn_protocols = alpn,
    };
}

fn encodeClientHelloWithPskForTest(
    buf: []u8,
    key: x25519.PublicKey,
    server_name: ?[]const u8,
    alpn: root.AlpnProtocols,
    psk_mode: client_hello.PskKeyExchangeMode,
    identity: []const u8,
    obfuscated_ticket_age: u32,
    binder_len: u8,
    offer_early_data: bool,
) !client_hello.PskEncodeResult {
    const p256_key: ?p256.PublicKey = if (comptime firstFlightGroupForTest() == .x25519)
        null
    else
        (try testP256KeyPair()).public_key;
    const params: client_hello.EncodeParams = .{
        .random = .zero,
        .public_key = key,
        .public_key_p256 = p256_key,
        .server_name = server_name,
        .alpn_protocols = alpn,
    };
    return client_hello.encodeWithPsk(buf, params, .{
        .mode = psk_mode,
        .identity = identity,
        .obfuscated_ticket_age = obfuscated_ticket_age,
        .binder_len = binder_len,
        .early_data = if (offer_early_data) .offer else .none,
    });
}

/// These tests rewrite an X25519 first flight or hand-build the default
/// transcript, which an approved-only build does not produce. Their subject is
/// the default profile, so they do not apply there.
fn skipOutsideDefaultFirstFlight() error{SkipZigTest}!void {
    if (!root.capabilities.supportsGroup(.client, .x25519)) return error.SkipZigTest;
}

test "ServerConfig.validate reports invalid lists and missing P-384 material" {
    var keypairs: KeyPairs = try .init(.generate());
    defer keypairs.secureZero();
    var config: ServerConfig = .{};
    config.hybrid_groups = &.{ .x25519_mlkem768, .x25519_mlkem768 };
    try testing.expectError(error.InvalidHybridPolicy, config.validate(&keypairs));

    config.hybrid_groups = &.{.secp384r1_mlkem1024};
    if (capabilities.supportsHybridGroup(.server, .secp384r1_mlkem1024)) {
        try testing.expectError(error.MissingP384KeyPair, config.validate(&keypairs));
    } else {
        try testing.expectError(error.HybridGroupUnavailable, config.validate(&keypairs));
    }
}

pub const CredentialError = certificate.ChainSignatureSchemesError;

pub const Credentials = struct {
    chain: CertificateChain,
    signer: Signer,
};

const ConfiguredCredentials = union(enum) {
    none,
    single: Credentials,
    list: []const Credentials,
};

state: State,
keypairs: KeyPairs,
random: Random,
negotiated_group: NamedGroup,
suite: CipherSuite,
suite_state: Suite,
supported_suites: []const CipherSuite,
hybrid_groups: []const NamedGroup,
alpn_protocols: root.AlpnProtocols,
client_auth: ClientAuthPolicy,
/// Policy for verifying client certificate chains. Initialized from ServerConfig.
client_cert_policy: certificate.Policy,
/// Leaf public key extracted from the client Certificate, retained until
/// CertificateVerify verification. Copied so it survives across records.
client_leaf_pub_key: ClientLeafPubKeyBuffer,
/// Caller-owned storage containing the verified client leaf certificate DER.
client_cert: HandshakeBuffer,
/// Transcript hash through the server Finished, snapshotted when the server
/// flight is emitted. RFC 8446 §7.1: application traffic secrets are derived
/// from the transcript through the server Finished, independent of any client
/// Certificate/CertificateVerify that follows. Without this snapshot the
/// client-auth path would derive app secrets from the wrong transcript.
server_finished_hash: [48]u8,
server_finished_hash_len: u8,
selected_alpn: ?[]const u8,
/// Recognized CertificateVerify schemes from the current ClientHello. Copied
/// because the caller's ClientHello record does not outlive the next input.
offered_signature_schemes: signature.OfferedSchemes,
/// Effective certificate signature schemes from the current ClientHello:
/// `signature_algorithms_cert` when present, else `signature_algorithms`.
offered_cert_signature_schemes: signature.OfferedCertificateSchemes,
/// Required certificate signature schemes precomputed when `.single`
/// credentials are configured, avoiding per-handshake DER parsing.
single_cert_schemes: signature.OfferedCertificateSchemes,
/// SNI hostname sent by the client in the server_name extension (RFC 6066 §3).
/// Populated after acceptClientHello / handleRecord returns the first write event.
/// Points into the ClientHello message buffer (the caller-owned record
/// buffer or the handshake reassembly buffer). Copy if needed beyond the
/// next handleRecord call.
client_server_name: ?[]const u8,
rx: RecordLayer,
tx: RecordLayer,
/// Set when an engine call hands the caller bytes that must be written before
/// more input can be safely processed. Prevents dropped ServerHello/flight/app
/// data from silently desynchronizing traffic keys.
pending_write: PendingWrite,
/// Monotonic one-byte nonces structurally enforce uniqueness for the bounded
/// ticket burst accepted by tls clients. At most one PSK may be prepared ahead.
ticket_nonce_state: TicketNonceState,
ticket_compatibility: TicketCompatibility,
tx_owner: TxOwner,
/// Most recent non-close_notify peer alert (RFC 8446 §6.2); close_notify (§6.1)
/// never sets it.
last_peer_alert: ?alert.Alert,
/// Caller storage for retained traffic secrets, or null when not requested.
traffic_secret_storage: ?*traffic_secrets.TrafficSecrets,
/// Extensions this server sends and requires, plus where the client's land.
extra_extensions: []const extension_type.ExtraExtension,
required_extensions: []const u16,
peer_extensions: ?*encrypted_extensions.ExtensionSink,
/// The required extension the client omitted, or 0.
missing_extension: u16,
post_handshake_count: u8,
/// An inbound KeyUpdate request must be answered before kTLS handoff.
key_update_obligation: handshake.KeyUpdateObligation,
retry_transcript: ?RetryTranscript,
retry_ch1_digest: ?RetryClientHelloDigest,
/// ClientHello1 PSK identity continuity metadata (RFC 8446 §4.1.2),
/// captured when the server sends a HelloRetryRequest and consumed when
/// processing ClientHello2. See RetryPskCapture.
retry_psk: RetryPskCapture,
retry_selected_group: ?NamedGroup,
/// PSK selected from the client's pre_shared_key offer (RFC 8446 §4.2.11),
/// set when the server resumes. `selected_psk_index` is echoed in the
/// ServerHello pre_shared_key extension. The PSK bytes are caller-owned (the
/// PskLookup outlives the handshake).
selected_psk: ?PskEntry,
selected_psk_index: u16,
/// Early traffic (0-RTT) receive RecordLayer, installed when the client
/// offers early_data and a PSK is selected. RFC 8446 §4.2.10, §7.1.
early_rx: ?RecordLayer,
/// max_early_data_size from the selected PSK's ticket policy. The server
/// rejects early data exceeding this limit.
early_data_limit: ?u32,
early_data_received: u32,
/// RFC 8446 §4.5 — set when the client's EndOfEarlyData has been received
/// and verified under the early traffic key. The server expects this before
/// the client Finished when it accepted 0-RTT (early_rx != null).
end_of_early_data_received: bool,
/// RFC 8446 §4.2.10 — skip mode for 0-RTT records already in flight after
/// this server declined the client's early_data offer. See `EarlyDataSkip`.
early_data_skip: EarlyDataSkip,
/// Wire payload bytes discarded so far in a skip window, bounded by
/// `early_data_skip_limit` (copied from Config; the engine keeps it because
/// Config is not retained).
early_data_skip_bytes: u32,
early_data_skip_limit: u32,
/// Caller-configured PSK lookup (from Config.psk_lookup). Carried on state
/// so processClientHelloMessage can use it.
psk_lookup: ?PskLookup,
/// Caller-owned certificate DER slices and signer used for the authenticated
/// server flight. The DER bytes, slice-of-slices, candidate slice, and
/// PrivateKey backing each Signer must outlive this handshake. tls stores
/// references and does not copy or own credential memory.
server_credentials: ConfiguredCredentials,
/// Set before server-flight assembly mutates the transcript, so a terminal
/// failure cannot be retried into a duplicate Finished or key/nonce reuse.
server_flight_sent: bool,

/// Caller-owned storage for reassembling a fragmented plaintext
/// ClientHello/ClientHello2 across records. Set via useHandshakeBuffer().
/// Empty means fragmented messages are rejected with IncompleteRecord.
/// Capacity is caller-determined; ch_reassembly_buffer_size is the
/// recommended minimum (two record payloads + handshake header).
/// RFC 8446 §5.1.
ch_buf: HandshakeBuffer,
/// Total handshake message length expected (4 + body_len from the handshake
/// header in the first fragment). Valid only when ch_buf.len > 0.
ch_expected: usize,

/// Fixed-size buffer for reassembling a fragmented client Finished message
/// across encrypted records (application_data → inner handshake).
/// Verify data is at most 48 bytes (SHA-384 output length) plus the 4-byte
/// handshake header, so a small fixed buffer is sufficient. RFC 8446 §5.1.
/// Only appendSlice writes it and every reset is a secureClear, so no byte
/// past `len` was written since the last wipe: deinit clears the used span,
/// not the full 16 KiB (the no-client-auth Finished rarely fragments at all).
fin_frag: FinishedFragmentBuffer,

/// Fixed-size buffer for reassembling fragmented post-handshake KeyUpdate
/// messages across encrypted records. KeyUpdate is always a 4-byte handshake
/// header plus a 1-byte request body. RFC 8446 §5.1, §4.6.3.
ku_frag: KeyUpdateFragmentBuffer,

pub fn init(server_config: ServerConfig, config: Config) ServerHandshake {
    var client_cert_policy: certificate.Policy = .init;
    client_cert_policy.bundle = server_config.client_auth_bundle;
    client_cert_policy.insecure_no_chain_anchor = server_config.insecure_no_client_chain_anchor;
    client_cert_policy.now_sec = server_config.client_auth_now_sec;
    client_cert_policy.leaf_usage = .client_auth;
    return .{
        .state = .wait_ch,
        .keypairs = config.keypairs,
        .random = config.random,
        .negotiated_group = .x25519,
        .suite = .aes_128_gcm_sha256,
        .suite_state = undefined,
        .supported_suites = server_config.supported_suites,
        .hybrid_groups = server_config.hybrid_groups,
        .alpn_protocols = server_config.alpn_protocols,
        .client_auth = server_config.client_auth,
        .client_cert_policy = client_cert_policy,
        // Spelled out, not left to a `.empty` constant: a default (or a
        // decl constant) with an undefined buffer lowers to one aggregate
        // store that LLVM turns into a zero fill of the whole buffer —
        // 17 KiB of memset per handshake for these three. The literal
        // stores only `len`.
        .client_leaf_pub_key = .{ .buffer = undefined, .len = 0 },
        .client_cert = if (config.client_cert_buffer) |buf| .init(buf) else .empty,
        .server_finished_hash = @splat(0),
        .server_finished_hash_len = 0,
        .selected_alpn = null,
        .offered_signature_schemes = .empty,
        .offered_cert_signature_schemes = .empty,
        .single_cert_schemes = .empty,
        .client_server_name = null,
        .rx = undefined,
        .tx = undefined,
        .pending_write = .idle,
        .ticket_nonce_state = .{ .next = 0 },
        .ticket_compatibility = .unavailable,
        .tx_owner = .userspace,
        .last_peer_alert = null,
        .traffic_secret_storage = config.traffic_secrets,
        .extra_extensions = config.extra_extensions,
        .required_extensions = config.required_extensions,
        .peer_extensions = config.peer_extensions,
        .missing_extension = 0,
        .post_handshake_count = 0,
        .key_update_obligation = .none,
        .retry_transcript = null,
        .retry_ch1_digest = null,
        .retry_psk = .none,
        .retry_selected_group = null,
        .selected_psk = null,
        .selected_psk_index = 0,
        .early_rx = null,
        .early_data_limit = null,
        .early_data_received = 0,
        .end_of_early_data_received = false,
        .early_data_skip = .off,
        .early_data_skip_bytes = 0,
        .early_data_skip_limit = server_config.early_data_skip_limit,
        .psk_lookup = server_config.psk_lookup,
        .server_credentials = .none,
        .server_flight_sent = false,
        .ch_buf = if (config.reassembly) |buf| .init(buf) else .empty,
        .ch_expected = 0,
        .fin_frag = .{ .buffer = undefined, .len = 0 },
        .ku_frag = .{ .buffer = undefined, .len = 0 },
    };
}

/// Release backend handles and zero every secret this engine owns inline.
///
/// Does NOT touch caller-owned storage. The ClientHello reassembly buffer from
/// `useHandshakeBuffer`, the credential chain from `setCredentials`, and the
/// `RecordBuffer` storage are lent to the engine, so zeroing them is the
/// caller's call at the point they are declared. `self.* = undefined` is not a
/// wipe either: it is a no-op in ReleaseFast, which is why the secrets below
/// are cleared explicitly with volatile stores. See #81.
pub fn deinit(self: *ServerHandshake) void {
    switch (self.state) {
        .wait_client_finished, .connected => {
            self.rx.deinit();
            self.tx.deinit();
            self.suite_state.secureZero();
        },
        // rx/tx and their backend contexts moved to the extracted
        // EstablishedSession and were already wiped at extraction
        // (secureZeroMovedFrom); never deinit them here. suite_state is this
        // engine's own duplicate of the secret bytes, so it is still wiped.
        .extracted => self.suite_state.secureZero(),
        .wait_ch => {},
    }
    // PSK admission can install early RX before key exchange rejects ClientHello.
    if (self.early_rx) |*early_rx| early_rx.deinit();
    self.keypairs.secureZero();
    self.fin_frag.secureClear();
    self.ku_frag.secureZero();
    self.client_leaf_pub_key.secureZero();
    self.* = undefined;
}

pub fn supportSuites(self: *ServerHandshake, suites: []const CipherSuite) void {
    assert(self.state == .wait_ch);
    self.supported_suites = suites;
}

pub fn supportAlpn(self: *ServerHandshake, protocols: root.AlpnProtocols) void {
    assert(self.state == .wait_ch);
    self.alpn_protocols = protocols;
}

/// Select and verify a PSK identity from a parsed ClientHello (RFC 8446
/// §4.2.11). For each offered identity, look up the PSK via `lookup`, derive
/// the binder key, compute the binder transcript hash over `msg[0..
/// parsed.binders_offset]`, and compare to the offered binder. Returns the
/// first known hash-compatible entry when its binder verifies, or null if the
/// client offered no PSK or no identity resolved. A known identity with a bad
/// binder returns `error.InvalidPskBinder`. Malformed binders return a parse error.
pub fn selectPsk(
    parsed: client_hello.Parsed,
    msg: []const u8,
    lookup: PskLookup,
    negotiated_suite: CipherSuite,
) error{ InvalidExtensionLength, InvalidVectorLength, UnexpectedEof, InvalidPskBinder }!?struct {
    entry: PskEntry,
    identity_index: usize,
} {
    const selection = try selectPskWithTranscript(parsed, msg, lookup, negotiated_suite, null);
    return if (selection) |selected| .{
        .entry = selected.entry,
        .identity_index = selected.identity_index,
    } else null;
}

fn selectPskWithTranscript(
    parsed: client_hello.Parsed,
    msg: []const u8,
    lookup: PskLookup,
    negotiated_suite: CipherSuite,
    retry_transcript: ?*const RetryTranscript,
) error{
    InvalidExtensionLength,
    InvalidVectorLength,
    UnexpectedEof,
    InvalidPskBinder,
}!?PskSelection {
    const psk_ext = parsed.psk_ext orelse return null;
    // PskOfferIter bounds both readers to their own vectors: a truncated or
    // slack-padded identities vector is a clean error, never the usize
    // underflow the unbounded inline walk had on `vector_end - pos`
    // (#103 review P1).
    var iter = try client_hello.PskOfferIter.init(psk_ext);

    const prefix = msg[0..parsed.binders_offset];
    var idx: usize = 0;
    while (try iter.next()) |offer| {
        if (lookup.lookup(lookup.context, offer.identity)) |entry| {
            if (entry.cipher_suite.hash() != negotiated_suite.hash()) {
                idx += 1;
                continue;
            }
            const ok = switch (entry.cipher_suite) {
                .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => verifyBinderSha(
                    hkdf.HkdfSha256,
                    Sha256,
                    entry.psk,
                    entry.kind,
                    prefix,
                    offer.binder,
                    if (retry_transcript) |rt| switch (rt.*) {
                        .sha256 => |*transcript| transcript,
                        .sha384 => unreachable,
                    } else null,
                ),
                .aes_256_gcm_sha384 => verifyBinderSha(
                    hkdf.HkdfSha384,
                    Sha384,
                    entry.psk,
                    entry.kind,
                    prefix,
                    offer.binder,
                    if (retry_transcript) |rt| switch (rt.*) {
                        .sha256 => unreachable,
                        .sha384 => |*transcript| transcript,
                    } else null,
                ),
            };
            if (ok) return .{ .entry = entry, .identity_index = idx };
            return error.InvalidPskBinder;
        }
        idx += 1;
    }
    return null;
}

/// RFC 8446 §4.2.10 — 0-RTT requires the ticket's ALPN to equal the new
/// connection's selected ALPN. Both absent counts as equal; exactly one
/// absent does not.
fn alpnMatches(ticket_alpn: ?[]const u8, selected: ?[]const u8) bool {
    if (ticket_alpn == null and selected == null) return true;
    if (ticket_alpn == null or selected == null) return false;
    return mem.eql(u8, ticket_alpn.?, selected.?);
}

fn verifyBinderSha(
    comptime H: type,
    comptime Hash: type,
    psk: []const u8,
    psk_kind: PskKind,
    prefix: []const u8,
    offered_binder: []const u8,
    initial_transcript: ?*const Hash,
) bool {
    if (offered_binder.len != H.prk_len) return false;
    var early = H.pskEarlySecret(psk);
    defer early.secureZero();
    var binder_key = H.binderKey(early, psk_kind);
    defer binder_key.secureZero();
    var fin_key = H.finishedKey(.{ .data = binder_key.data });
    defer fin_key.secureZero();
    var transcript: Hash = if (initial_transcript) |initial| initial.* else .init(.{});
    transcript.update(prefix);
    const digest = transcript.peek();
    var th: H.TranscriptHash = undefined;
    @memcpy(th.data[0..], digest[0..]);
    const expected = H.binder(fin_key, &th);
    const Binder = [H.prk_len]u8;
    return std.crypto.timing_safe.eql(Binder, offered_binder[0..H.prk_len].*, expected);
}

/// Store caller-owned credentials for the authenticated server flight.
/// Validates the chain's DER structure and certificate signature algorithms
/// now so an unreadable chain fails at configuration time rather than on every
/// handshake. The certificate DER slices and the PrivateKey backing `signer`
/// must outlive this handshake. tls keeps references; it does not copy or own
/// credentials.
pub fn setCredentials(
    self: *ServerHandshake,
    certs_der: []const []const u8,
    signer: Signer,
) CredentialError!void {
    try self.setCertificateChain(.init(certs_der), signer);
}

/// Store a caller-owned certificate chain and signer for the authenticated
/// server flight. See setCredentials for lifetime and validation requirements.
pub fn setCertificateChain(
    self: *ServerHandshake,
    chain: CertificateChain,
    signer: Signer,
) CredentialError!void {
    assert(self.state == .wait_ch);
    const required = try chain.requiredSignatureSchemes();
    self.single_cert_schemes = required;
    self.server_credentials = .{ .single = .{ .chain = chain, .signer = signer } };
}

/// Store caller-owned candidate credentials in server preference order for
/// the authenticated server flight. Validates every candidate chain at
/// configuration time. Flight selection picks the first candidate whose signer
/// scheme is in `signature_algorithms` and whose certificate chain matches the
/// client's effective `signature_algorithms_cert` list
/// (RFC 8446 §4.2.3, §4.4.2.2, §4.4.3). The slice, certificate DER bytes, and
/// PrivateKey backing each Signer must outlive this handshake.
pub fn setCredentialCandidates(
    self: *ServerHandshake,
    candidates: []const Credentials,
) CredentialError!void {
    assert(self.state == .wait_ch);
    if (candidates.len == 0) return error.EmptyCertificateChain;
    for (candidates) |candidate| {
        _ = try candidate.chain.requiredSignatureSchemes();
    }
    self.single_cert_schemes = .empty;
    self.server_credentials = .{ .list = candidates };
}

/// Provide caller-owned storage for reassembling a fragmented plaintext
/// ClientHello/ClientHello2 across records. Without this, a fragmented
/// ClientHello is rejected with IncompleteRecord (maps to decode_error alert).
/// The storage must live at least until the handshake reaches
/// wait_client_finished. ch_reassembly_buffer_size is the recommended minimum.
///
/// The caller owns clearing it. Reassembled handshake plaintext stays in this
/// buffer after `deinit`, which never writes to memory it was lent; zero it
/// where it is declared if that matters to you. See #81.
pub fn useHandshakeBuffer(self: *ServerHandshake, storage: []u8) void {
    assert(self.state == .wait_ch);
    assert(self.ch_buf.len == 0);
    self.ch_buf = .init(storage);
}

/// Provide caller-owned storage for retaining the verified client leaf
/// certificate DER (see `clientCertificateDer`). Without it the leaf is
/// verified and discarded: `clientCertificateDer` returns null after the
/// handshake. Equivalent to `Config.client_cert_buffer`, for callers that
/// construct the engine before they own the storage. Must be called before
/// the handshake starts; the storage must outlive the engine. The caller owns
/// clearing it (#81): the retained DER survives `deinit` untouched.
///
/// RFC 8446 §4.4.2, §4.4.3.
/// Provide caller-owned storage for the traffic secrets. Equivalent to setting
/// `Config.traffic_secrets` at construction. The caller owns clearing it: the
/// engine writes the secrets there and never wipes lent memory on teardown.
pub fn useTrafficSecretStorage(
    self: *ServerHandshake,
    storage: *traffic_secrets.TrafficSecrets,
) void {
    assert(self.state == .wait_ch);
    storage.* = .init();
    self.traffic_secret_storage = storage;
}

/// The retained traffic secrets, or `error.NotRetained` when the caller did not
/// ask for them. Never returns zeros: an absent request is an error, not an
/// empty answer. Fields are null until the handshake derives them.
pub fn trafficSecrets(
    self: *const ServerHandshake,
) error{NotRetained}!*const traffic_secrets.TrafficSecrets {
    return self.traffic_secret_storage orelse error.NotRetained;
}

/// The required extension the client omitted, or 0. Meaningful only after
/// `error.MissingRequiredExtension`.
pub fn missingExtension(self: *const ServerHandshake) u16 {
    return self.missing_extension;
}

pub fn useClientCertificateBuffer(self: *ServerHandshake, storage: []u8) void {
    assert(self.state == .wait_ch);
    assert(self.client_cert.buffer.len == 0);
    self.client_cert = .init(storage);
}

/// Return the selected ALPN protocol after the first ClientHello is processed.
/// After HelloRetryRequest, the value reflects ClientHello1 until ClientHello2
/// arrives; ClientHello2's offer is validated to match before this is updated.
/// A caller that continues after ignoring a rejected ClientHello2 must not treat
/// its changed offer as selected.
pub fn selectedAlpnProtocol(self: *const ServerHandshake) ?[]const u8 {
    return self.selected_alpn;
}

/// Return the cipher suite selected for this connection. Valid after the
/// ClientHello is accepted.
pub fn cipherSuite(self: *const ServerHandshake) CipherSuite {
    assert(self.state != .wait_ch);
    return self.suite;
}

/// Return the SNI hostname from the ClientHello server_name extension, or null
/// if the client did not send one. Available after the first handleRecord/
/// acceptClientHello call returns. After HelloRetryRequest, this reflects
/// ClientHello1 until ClientHello2 arrives; ClientHello2's SNI is validated to
/// match before this is updated. A caller that ignores a rejected ClientHello2
/// must not route using its changed SNI. Points into the caller's record buffer
/// — copy before the next call if you need it longer.
///
/// The result contains 1–253 untrusted bytes. The engine does not validate
/// DNS labels or perform IDNA conversion. SNI does not authorize a client.
///
/// RFC 6066 §3 — server_name extension.
pub fn clientServerName(self: *const ServerHandshake) ?[]const u8 {
    return self.client_server_name;
}

/// Return the retained, verified client leaf certificate DER. Available only
/// after the handshake reaches the authenticated connected state. Null means
/// no client certificate was presented or no retention buffer was configured.
///
/// RFC 8446 §4.4.2, §4.4.3.
pub fn clientCertificateDer(self: *const ServerHandshake) ?[]const u8 {
    if (self.state != .connected) return null;
    if (self.client_cert.len == 0) return null;
    return self.client_cert.constSlice();
}

/// Parse the retained, verified client leaf certificate. See
/// `clientCertificateDer` for availability and absence semantics.
///
/// RFC 8446 §4.4.2, §4.4.3.
pub fn clientCertificate(self: *const ServerHandshake) ?Certificate.Parsed {
    const der = self.clientCertificateDer() orelse return null;
    const cert: Certificate = .{ .buffer = der, .index = 0 };
    return cert.parse() catch return null;
}

pub fn completeWrite(self: *ServerHandshake) void {
    self.pending_write.clear();
}

/// Most recent non-close_notify peer alert (RFC 8446 §6.2), or null if none.
/// A later peer alert replaces an earlier one; close_notify (§6.1) and
/// malformed records leave it unchanged. If another task owns RX through
/// `receiveRecord`, read this only after that task joins.
pub fn lastPeerAlert(self: *const ServerHandshake) ?alert.Alert {
    return self.last_peer_alert;
}

/// Extract the compact established-session engine at handshake completion.
/// Call exactly once, while `isConnected()`: the returned session owns the
/// traffic record layers, their sequences, and their backend contexts from
/// here on, plus the application traffic secrets, the KeyUpdate reassembly
/// fragment, the consecutive-KeyUpdate counter, the last peer alert, any owed
/// KeyUpdate response, and the pending-write latch. A KeyUpdate response owed
/// at the completion boundary, or a KeyUpdate fragment reassembled across the
/// extraction point, carries over exactly.
///
/// Everything only needed during the handshake stays here and is NOT carried
/// over: flight staging, ClientHello reassembly, the transcript, key exchange,
/// PSK/early-data state, and ticket machinery. Issue NewSessionTickets (and
/// discard any prepared one) BEFORE extracting — the established session can
/// neither prepare nor send tickets.
///
/// Both record directions must be userspace when extracting. TX ownership is
/// tracked and asserted (`tx_owner`); RX ownership is not, so it is a caller
/// contract: a kernel-installed RX leaves this session's userspace RX sequence
/// stale, and misuse fails loudly (AuthenticationFailed). kTLS callers keep
/// using this engine in both directions.
///
/// `self` transitions to `.extracted` and must not be used again except to
/// `deinit` it. Extraction wipes the moved-from record layers; deinit wipes
/// the remaining duplicated traffic secrets and handshake keypairs without
/// releasing the session's contexts. Deinit before re-initializing a pooled
/// handshake engine.
pub fn extractEstablished(self: *ServerHandshake) EstablishedSession {
    assert(self.state == .connected);
    assert(self.tx_owner == .userspace);
    assert(self.early_rx == null);
    assert(!self.hasPendingTicket());
    var established = EstablishedSession.init(self.rx, self.tx, self.suite_state);
    established.ku_frag = self.ku_frag;
    established.post_handshake_count = self.post_handshake_count;
    established.last_peer_alert = self.last_peer_alert;
    established.key_update_obligation = self.key_update_obligation;
    established.pending_write = self.pending_write;
    // Ownership of the backend AEAD contexts in rx/tx moves with the copy;
    // this engine must never deinit or use them again. Wipe the bytes left
    // behind immediately — without freeing the moved contexts — so no
    // duplicate traffic-key material survives in the pooled engine: on the
    // inline-context backends (AWS-LC, BoringSSL) those bytes ARE the live
    // keys, and on OpenSSL they are the key/IV duplicates plus stale context
    // pointers. This covers the pool that never deinits the slot, too.
    self.rx.secureZeroMovedFrom();
    self.tx.secureZeroMovedFrom();
    self.state = .extracted;
    return established;
}

pub fn isConnected(self: *const ServerHandshake) bool {
    return self.state == .connected;
}

/// True when this connection authenticated with a caller-provided PSK.
/// Ticket policy can use this to bound chains of resumed sessions.
pub fn isResumed(self: *const ServerHandshake) bool {
    assert(self.state == .connected);
    return self.selected_psk != null;
}

/// Prepare caller-owned key material for one NewSessionTicket. tls assigns a
/// unique nonce from a bounded 32-ticket sequence and derives the matching PSK;
/// the caller uses the PSK to stage a stateful lookup row or build an
/// authenticated stateless identity, then passes this object unchanged to
/// `sendNewSessionTicket`.
///
/// Ticket storage, expiration, rotation, replay handling, chain lifetime, and
/// any client-auth identity carried across resumption remain caller policy.
/// RFC 8446 §4.6.1.
pub fn deriveTicketPsk(self: *ServerHandshake) PrepareTicketError!TicketPsk {
    assert(self.state == .connected);
    if (self.tx_owner == .kernel) return error.KtlsTxActive;
    if (self.ticket_compatibility != .psk_dhe_ke)
        return error.IncompatiblePskModes;
    const nonce = switch (self.ticket_nonce_state) {
        .next => |next| next,
        .prepared => return error.PendingTicket,
    };
    if (nonce >= max_new_session_tickets) return error.TooManyNewSessionTickets;

    var ticket: TicketPsk = .init(self.suite, .{nonce});
    switch (self.suite_state) {
        inline .sha256, .sha384 => |*s| {
            if (!s.resumption_master_valid) return error.NoResumptionSecret;
            var psk = @TypeOf(s.*).Hkdf.resumptionPsk(
                s.resumption_master,
                &ticket.ticket_nonce,
            );
            defer psk.secureZero();
            ticket.psk.appendSliceAssumeCapacity(&psk.data);
        },
        else => unreachable,
    }
    self.ticket_nonce_state = .{ .prepared = nonce };
    return ticket;
}

/// Abandon one prepared ticket without sending it. Its nonce is burned, so a
/// later ticket cannot reuse the derived PSK. The supplied key material is erased.
pub fn discardTicketPsk(
    self: *ServerHandshake,
    ticket: *TicketPsk,
) error{InvalidTicketPsk}!void {
    const nonce = switch (self.ticket_nonce_state) {
        .prepared => |prepared| prepared,
        .next => return error.InvalidTicketPsk,
    };
    if (ticket.ticket_nonce[0] != nonce) return error.InvalidTicketPsk;
    self.ticket_nonce_state = .{ .next = nonce + 1 };
    ticket.secureZero();
}

/// True while wire bytes returned by the engine still await transport
/// acknowledgement through `completeWrite()`.
pub fn hasPendingWrite(self: *const ServerHandshake) bool {
    return self.pending_write.isPending();
}

/// True after ticket key material has been prepared but before the ticket is
/// emitted or explicitly discarded.
pub fn hasPendingTicket(self: *const ServerHandshake) bool {
    return self.ticket_nonce_state == .prepared;
}

/// RFC 8446 §4.6.3 — true after receiving update_requested until the required
/// update_not_requested response has been generated.
pub fn hasPendingKeyUpdateResponse(self: *const ServerHandshake) bool {
    return self.key_update_obligation == .response_owed;
}

pub fn needsServerFlight(self: *const ServerHandshake) bool {
    return self.state == .wait_client_finished;
}

/// Connected-state event shape, shared with the extracted EstablishedSession
/// (see handshake.zig).
pub const Event = handshake.Event;

/// Connected-state receive result. This path owns only RX state, so callers can
/// process inbound records while an unrelated TX record remains in flight.
pub const ReceiveEvent = handshake.ReceiveEvent;

/// Surfaced when a peer KeyUpdate changes one or both traffic-key epochs.
pub const KeyUpdateEvent = handshake.KeyUpdateEvent;

pub const AcceptError =
    frame.ParseError || client_hello.ParseError || server_hello.EncodeError || aead.Error ||
    hybrid_kex.Error || ConfigError || error{
        IncompleteRecord,
        UnexpectedRecord,
        UnsupportedCipherSuite,
        NoApplicationProtocol,
        IdentityElement,
        IllegalParameter,
        LibcryptoFailed,
        InvalidPskBinder,
        TooManyPskIdentities,
        /// A caller-required extension was absent from the ClientHello;
        /// `missingExtension()` names it. RFC 8446 §6.2 `missing_extension`.
        MissingRequiredExtension,
        /// `Config.peer_extensions` ran out of slots.
        ExtensionSinkFull,
    };

pub const FlightError =
    encrypted_extensions.EncodeError ||
    certificate_request.EncodeError ||
    certificate.EncodeError ||
    CredentialError ||
    RecordLayer.EncryptError ||
    SignError ||
    error{ MissingServerCredentials, NoCommonSignatureScheme, PendingWrite };

pub const ClientFinishedError =
    RecordLayer.DecryptError ||
    finished.VerifyError ||
    frame.ParseError ||
    certificate.ParseError ||
    certificate.VerifyError ||
    error{
        UnexpectedRecord,
        UnexpectedMessage,
        ClientCertificateRequired,
        UnsupportedClientCertificate,
        CertificateKeyTooLarge,
        ClientCertificateTooLarge,
    };

pub const SendError = handshake.SendError;
pub const PrepareTicketError = error{
    NoResumptionSecret,
    IncompatiblePskModes,
    PendingTicket,
    TooManyNewSessionTickets,
    KtlsTxActive,
};
pub const TicketSendError = SendError || NewSessionTicket.EncodeError || error{
    InvalidTicketPsk,
    IncompatiblePskModes,
    KtlsTxActive,
};
pub const KtlsTxTransferError = error{
    PendingWrite,
    PendingKeyUpdateResponse,
    PendingTicket,
};
pub const ReceiveError = handshake.ReceiveError;
pub const HandleError =
    AcceptError || FlightError || ClientFinishedError ||
    ReceiveError || SendError || alert.ParseError ||
    error{ PendingWrite, EarlyDataSkipLimitExceeded };
pub const AlertError = handshake.AlertError;

/// Consume a plaintext ClientHello record and emit a plaintext ServerHello
/// record. The returned bytes must be written before continuing the handshake.
/// Installs handshake traffic keys for the encrypted server flight.
/// RFC 8446 §4.1.2, §4.1.3, §5.1, §7.1.
pub fn acceptClientHello(
    self: *ServerHandshake,
    record: []const u8,
    out: []u8,
) AcceptError![]const u8 {
    assert(self.state == .wait_ch);
    assert(self.ch_buf.len == 0); // no reassembly in progress
    const hdr = try frame.parseHeader(record);
    if (hdr.content_type != .handshake) return error.UnexpectedRecord;
    if (record.len < frame.header_len + hdr.length()) return error.IncompleteRecord;
    return self.processClientHelloMessage(record[frame.header_len..][0..hdr.length()], out);
}

/// Clear every per-ClientHello negotiation field so a ClientHello that
/// fails after PSK selection leaves nothing for the next attempt: no stale
/// credential, no live 0-RTT key, no stale ALPN/SNI/ticket policy. The
/// engine stays in .wait_ch so the embedder may retry with a fresh
/// ClientHello; that retry must negotiate purely from its own contents.
fn resetNegotiationState(self: *ServerHandshake) void {
    if (self.early_rx) |*early_rx| early_rx.deinit();
    self.early_rx = null;
    self.early_data_limit = null;
    self.early_data_received = 0;
    self.end_of_early_data_received = false;
    self.selected_psk = null;
    self.selected_psk_index = 0;
    self.selected_alpn = null;
    self.offered_signature_schemes.clear();
    self.offered_cert_signature_schemes.clear();
    self.client_server_name = null;
    self.ticket_compatibility = .unavailable;
}

/// Clear 0-RTT/PSK selection state installed while inspecting a ClientHello
/// and arm the §4.2.10 HRR early-data skip window when that ClientHello
/// offered early_data. RFC 8446 §4.1.2/§4.2.10 — 0-RTT does not survive
/// HelloRetryRequest: a retained PSK must be selected again from ClientHello2
/// after its binder is recomputed over the retry transcript, and the client's
/// already-in-flight 0-RTT records must be skipped while ClientHello2 is
/// pending. Without this reset, a ClientHello2 that offers no acceptable PSK
/// could inherit stale selection or early_rx state from ClientHello1.
fn resetEarlyDataStateForRetry(self: *ServerHandshake, offered_early_data: bool) void {
    if (self.early_rx) |*early_rx| early_rx.deinit();
    self.early_rx = null;
    self.early_data_limit = null;
    self.early_data_received = 0;
    self.end_of_early_data_received = false;
    self.early_data_skip = if (offered_early_data) .await_client_hello2 else .off;
    self.early_data_skip_bytes = 0;
    self.selected_psk = null;
    self.selected_psk_index = 0;
}

fn supportsHybridGroup(self: *const ServerHandshake, group: NamedGroup) bool {
    const spec = group.hybridSpec() orelse return false;
    if (!capabilities.supportsHybridGroup(.server, group)) return false;
    if (spec.classical_group == .secp384r1 and self.keypairs.p384 == null)
        return false;
    return mem.findScalar(NamedGroup, self.hybrid_groups, group) != null;
}

fn validateHybridGroups(self: *const ServerHandshake) ConfigError!void {
    try validateHybridPolicy(self.hybrid_groups, &self.keypairs);
}

fn validateHybridPolicy(groups: []const NamedGroup, keypairs: *const KeyPairs) ConfigError!void {
    try capabilities.validateHybridGroups(.server, groups);
    if (capabilities.requiresP384(groups) and keypairs.p384 == null)
        return error.MissingP384KeyPair;
}

fn preferredHybridGroup(
    self: *const ServerHandshake,
    groups: client_hello.SupportedGroups,
) ?NamedGroup {
    for (self.hybrid_groups) |group| {
        if (groups.contains(group) and self.supportsHybridGroup(group)) return group;
    }
    return null;
}

fn preferredHybridShare(
    self: *const ServerHandshake,
    shares: []const client_hello.ParsedKemKeyShare,
) ?*const client_hello.ParsedKemKeyShare {
    for (self.hybrid_groups) |group| {
        for (shares) |*share| {
            if (share.group == group and self.supportsHybridGroup(group)) return share;
        }
    }
    return null;
}

fn encapsulateHybrid(
    self: *ServerHandshake,
    share: *const client_hello.ParsedKemKeyShare,
    server_share: *buffer.Array(u8, hybrid_kex.max_server_share_len),
    shared_secret: *buffer.Array(u8, hybrid_kex.max_shared_secret_len),
) hybrid_kex.Error!void {
    assert(server_share.len == 0);
    assert(shared_secret.len == 0);
    // Encapsulation writes our classical public key: derive it if deferred.
    try self.keypairs.deriveFor(share.group);
    const result = try hybrid_kex.encapsulate(
        share.group,
        share.data,
        &self.keypairs,
        server_share.unusedCapacitySlice(),
        shared_secret.unusedCapacitySlice(),
    );
    server_share.resize(@intCast(result.server_share.len));
    shared_secret.resize(@intCast(result.shared_secret.len));
}

fn selectHybridShare(
    self: *ServerHandshake,
    share: *const client_hello.ParsedKemKeyShare,
    server_share: *buffer.Array(u8, hybrid_kex.max_server_share_len),
    shared_secret: *buffer.Array(u8, hybrid_kex.max_shared_secret_len),
) hybrid_kex.Error!ClientKeyShare {
    // Once a configured hybrid share is selected, malformed key material or
    // provider failure aborts. There is no classical fallback after selection.
    try self.encapsulateHybrid(share, server_share, shared_secret);
    return .{ .kem = share.* };
}

/// Parse and process a complete ClientHello handshake message (4-byte header +
/// body). Called by acceptClientHello (fast path from a single record) and by
/// handleClientHelloRecord (after fragment reassembly).
fn processClientHelloMessage(
    self: *ServerHandshake,
    ch_msg: []const u8,
    out: []u8,
) AcceptError![]const u8 {
    assert(self.state == .wait_ch);
    assert((self.retry_transcript == null) == (self.retry_ch1_digest == null));
    // Transactional: a ClientHello that fails after PSK selection must not
    // leave its selection or 0-RTT key state for the next ClientHello (#160).
    self.offered_signature_schemes.clear();
    self.offered_cert_signature_schemes.clear();
    errdefer self.resetNegotiationState();
    // RFC 8446 §4.2.10 — ClientHello2 closes the HRR early-data skip window.
    // The window is armed only by the HelloRetryRequest response to
    // ClientHello1, so any ClientHello processed while it is open is
    // ClientHello2 (or an impostor the §4.1.2 retry validation below rejects
    // either way); application_data is no longer skippable afterwards.
    if (self.early_data_skip == .await_client_hello2) {
        self.early_data_skip = .off;
        self.early_data_skip_bytes = 0;
    }
    try self.validateHybridGroups();
    const ch = try client_hello.parse(ch_msg, .{});
    self.offered_signature_schemes.capture(ch.signature_schemes);
    self.offered_cert_signature_schemes.capture(ch.certificateSignatureSchemes());

    // Caller-required extensions must be present. The peer learns
    // `missing_extension` (RFC 8446 §6.2); the caller learns which type through
    // `missingExtension()`.
    for (self.required_extensions) |required| {
        const data = client_hello.extension(ch_msg, required) orelse {
            self.missing_extension = required;
            return error.MissingRequiredExtension;
        };
        if (self.peer_extensions) |sink| {
            if (!sink.append(.{ .extension_type = required, .data = data }))
                return error.ExtensionSinkFull;
        }
    }
    if (self.retry_ch1_digest) |ch1_digest| {
        const ch2_digest = retryClientHelloDigest(&ch);
        if (!mem.eql(u8, &ch1_digest, &ch2_digest)) return error.IllegalParameter;
        // RFC 8446 §4.1.2 — the pre_shared_key identities are the one field
        // the stable-field digest cannot cover: ages and binders may be
        // recomputed and hash-incompatible identities may be dropped (by
        // lookup entry or binder length, see retryPskRetention), while
        // added, replaced, reordered, or retained-but-dropped identities
        // are illegal.
        try self.enforceRetryPskContinuity(&ch);
    }
    // RFC 8446 §4.1.2, §4.2.10 — early_data MUST be removed in ClientHello2;
    // 0-RTT is not compatible with HelloRetryRequest.
    if (self.retry_ch1_digest != null and ch.offered_early_data)
        return error.IllegalParameter;
    const suite = if (self.retry_transcript == null)
        self.chooseSuite(ch) orelse return error.UnsupportedCipherSuite
    else
        self.suite;
    self.suite = suite;
    self.selected_alpn = ch.selectAlpn(self.alpn_protocols);
    if (ch.alpn_protocols.len != 0 and self.alpn_protocols.len != 0 and self.selected_alpn == null)
        return error.NoApplicationProtocol;
    self.client_server_name = ch.server_name;

    // RFC 8446 §4.2.9 — issue and accept tickets only for the forward-secret
    // psk_dhe_ke mode tls implements. Preserve the offer through the handshake
    // so post-handshake emission cannot create an unusable ticket.
    const offers_psk_dhe_ke = if (ch.psk_key_exchange_modes) |modes|
        mem.findScalar(
            u8,
            modes,
            @backingInt(client_hello.PskKeyExchangeMode.psk_dhe_ke),
        ) != null
    else
        false;
    self.ticket_compatibility = if (offers_psk_dhe_ke) .psk_dhe_ke else .unavailable;

    // Record a bad binder for a known identity, but let key-share selection
    // emit HelloRetryRequest before failing the handshake. Unknown identities
    // still fall through to certificate authentication.
    var invalid_psk_binder = false;

    // RFC 8446 §4.2.9 — pre_shared_key requires psk_key_exchange_modes.
    if (ch.psk_ext != null) {
        if (ch.psk_key_exchange_modes == null) return error.MissingExtension;
        // A PSK does not implicitly carry a client-certificate identity. When
        // fresh client authentication is configured, decline resumption and run
        // the authenticated handshake instead.
        if (offers_psk_dhe_ke and self.client_auth == .none) {
            if (self.psk_lookup) |lookup| {
                const retry_transcript: ?*const RetryTranscript =
                    if (self.retry_transcript) |*transcript| transcript else null;
                const selection = selectPskWithTranscript(
                    ch,
                    ch_msg,
                    lookup,
                    suite,
                    retry_transcript,
                ) catch |err| switch (err) {
                    error.InvalidPskBinder => blk: {
                        invalid_psk_binder = true;
                        break :blk null;
                    },
                    else => return err,
                };
                if (selection) |sel| {
                    self.selected_psk = sel.entry;
                    self.selected_psk_index = @intCast(sel.identity_index);
                    // 0-RTT (RFC 8446 §4.2.10): accept early data only when
                    // the selected identity is the first offered, the ticket's
                    // cipher suite equals the negotiated suite exactly, and
                    // the ticket's ALPN equals the selected ALPN. On any
                    // mismatch early_rx stays null and the trial-decrypt skip
                    // path below declines the in-flight 0-RTT records; the
                    // PSK itself is still accepted for resumption.
                    // The early traffic secret uses Hash(ClientHello) as the
                    // transcript hash (the full CH, including the binder).
                    if (ch.offered_early_data and sel.entry.max_early_data_size != null and
                        sel.identity_index == 0 and
                        sel.entry.cipher_suite == suite and
                        alpnMatches(sel.entry.alpn, self.selected_alpn))
                    {
                        self.early_data_limit = sel.entry.max_early_data_size;
                        switch (suite) {
                            .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
                                const H = hkdf.HkdfSha256;
                                const early = H.pskEarlySecret(sel.entry.psk);
                                var th: H.TranscriptHash = undefined;
                                Sha256.hash(ch_msg, &th.data, .{});
                                const early_traffic = H.clientEarlyTrafficSecret(early, &th);
                                self.early_rx = try H.makeRecordLayer(
                                    suite,
                                    early_traffic,
                                );
                            },
                            .aes_256_gcm_sha384 => {
                                const H = hkdf.HkdfSha384;
                                const early = H.pskEarlySecret(sel.entry.psk);
                                var th: H.TranscriptHash = undefined;
                                Sha384.hash(ch_msg, &th.data, .{});
                                const early_traffic = H.clientEarlyTrafficSecret(early, &th);
                                self.early_rx = try H.makeRecordLayer(
                                    suite,
                                    early_traffic,
                                );
                            },
                        }
                    }
                }
            }
        }
    }

    // RFC 10024 hybrid outputs remain in fixed-capacity stack storage. The
    // secret is zeroed after the key schedule consumes it.
    var hybrid_server_share: buffer.Array(u8, hybrid_kex.max_server_share_len) = .empty;
    var hybrid_secret: buffer.Array(u8, hybrid_kex.max_shared_secret_len) = .empty;
    defer hybrid_secret.secureZero();

    const client_key_share: ClientKeyShare = if (self.retry_selected_group) |selected_group|
        switch (selected_group) {
            .x25519 => if (capabilities.supportsGroup(.server, .x25519)) blk: {
                if (ch.public_key) |public_key| {
                    if (ch.public_key_p256 != null or ch.public_key_p384 != null or
                        ch.hybrid_key_shares.len != 0)
                    {
                        return error.IllegalParameter;
                    }
                    break :blk .{ .x25519 = public_key };
                }
                return error.IllegalParameter;
            } else return error.IllegalParameter,
            .secp256r1 => if (capabilities.supportsGroup(.server, .secp256r1)) blk: {
                if (ch.public_key_p256) |public_key| {
                    if (ch.public_key != null or ch.public_key_p384 != null or
                        ch.hybrid_key_shares.len != 0)
                    {
                        return error.IllegalParameter;
                    }
                    break :blk .{ .secp256r1 = public_key };
                }
                return error.IllegalParameter;
            } else return error.IllegalParameter,
            .secp384r1 => if ((capabilities.supportsGroup(.server, .secp384r1) and
                self.keypairs.p384 != null))
            blk: {
                if (ch.public_key_p384) |public_key| {
                    if (ch.public_key != null or ch.public_key_p256 != null or
                        ch.hybrid_key_shares.len != 0)
                    {
                        return error.IllegalParameter;
                    }
                    break :blk .{ .secp384r1 = public_key };
                }
                return error.IllegalParameter;
            } else return error.IllegalParameter,
            .x25519_mlkem768,
            .secp256r1_mlkem768,
            .secp384r1_mlkem1024,
            => blk: {
                if (!self.supportsHybridGroup(selected_group)) return error.IllegalParameter;
                if (ch.public_key != null or ch.public_key_p256 != null or
                    ch.public_key_p384 != null)
                {
                    return error.IllegalParameter;
                }
                if (ch.hybrid_key_shares.len != 1) return error.IllegalParameter;
                const share = &ch.hybrid_key_shares.constSlice()[0];
                if (share.group != selected_group) return error.IllegalParameter;
                try self.encapsulateHybrid(share, &hybrid_server_share, &hybrid_secret);
                break :blk .{ .kem = share.* };
            },
            else => return error.IllegalParameter,
        }
    else if (self.preferredHybridShare(ch.hybrid_key_shares.constSlice())) |share|
        try self.selectHybridShare(share, &hybrid_server_share, &hybrid_secret)
    else if (self.preferredHybridGroup(ch.groups)) |group| {
        const hrr = try self.encodeHelloRetryRequest(
            ch_msg,
            &ch,
            ch.legacy_session_id,
            suite,
            group,
            out,
        );
        self.resetEarlyDataStateForRetry(ch.offered_early_data);
        self.state = .wait_ch;
        return hrr;
    } else if (ch.public_key != null and capabilities.supportsGroup(.server, .x25519))
        .{ .x25519 = ch.public_key.? }
    else if (ch.public_key_p256 != null and capabilities.supportsGroup(.server, .secp256r1))
        .{ .secp256r1 = ch.public_key_p256.? }
    else if (ch.public_key_p384 != null and
        (capabilities.supportsGroup(.server, .secp384r1) and self.keypairs.p384 != null))
        .{ .secp384r1 = ch.public_key_p384.? }
    else if (ch.groups.contains(.x25519) and capabilities.supportsGroup(.server, .x25519)) {
        const hrr = try self.encodeHelloRetryRequest(
            ch_msg,
            &ch,
            ch.legacy_session_id,
            suite,
            .x25519,
            out,
        );
        self.resetEarlyDataStateForRetry(ch.offered_early_data);
        self.state = .wait_ch;
        return hrr;
    } else if (ch.groups.contains(.secp256r1) and capabilities.supportsGroup(.server, .secp256r1)) {
        const hrr = try self.encodeHelloRetryRequest(
            ch_msg,
            &ch,
            ch.legacy_session_id,
            suite,
            .secp256r1,
            out,
        );
        self.resetEarlyDataStateForRetry(ch.offered_early_data);
        self.state = .wait_ch;
        return hrr;
    } else if (ch.groups.contains(.secp384r1) and
        (capabilities.supportsGroup(.server, .secp384r1) and self.keypairs.p384 != null))
    {
        const hrr = try self.encodeHelloRetryRequest(
            ch_msg,
            &ch,
            ch.legacy_session_id,
            suite,
            .secp384r1,
            out,
        );
        self.resetEarlyDataStateForRetry(ch.offered_early_data);
        self.state = .wait_ch;
        return hrr;
    } else return error.UnsupportedKeyShare;

    if (invalid_psk_binder) return error.InvalidPskBinder;

    self.negotiated_group = switch (client_key_share) {
        .x25519 => .x25519,
        .secp256r1 => .secp256r1,
        .secp384r1 => .secp384r1,
        .kem => |*share| share.group,
    };
    // RFC 8446 §4.2.8 — the one point where a classical selection needs our
    // public key. A deferred key (KeyPairs.initDeferred) is derived for the
    // selected group only; a hybrid derived its key at encapsulation.
    try self.keypairs.deriveFor(self.negotiated_group);

    const server_key_share: server_hello.KeyShare = switch (client_key_share) {
        .x25519 => blk: {
            assert(self.keypairs.derived.contains(.x25519));
            break :blk .{ .x25519 = self.keypairs.x25519.public_key };
        },
        .secp256r1 => blk: {
            assert(self.keypairs.derived.contains(.p256));
            break :blk .{ .secp256r1 = self.keypairs.p256.public_key };
        },
        .secp384r1 => blk: {
            const keypair = if (self.keypairs.p384) |*pair| pair else unreachable;
            break :blk .{ .secp384r1 = keypair.public_key };
        },
        .kem => |*share| .{ .kem = .{
            .group = share.group,
            .data = hybrid_server_share,
        } },
    };

    const sh = if (self.selected_psk != null)
        try server_hello.encodeWithKeyShareAndPsk(
            out[frame.header_len..],
            self.random.data,
            ch.legacy_session_id,
            suite,
            &server_key_share,
            self.selected_psk_index,
        )
    else
        try server_hello.encodeWithKeyShare(
            out[frame.header_len..],
            self.random.data,
            ch.legacy_session_id,
            suite,
            &server_key_share,
        );
    const header: frame.Header = .init(.handshake, @intCast(sh.len));
    header.write(out[0..frame.header_len]);

    var out_len = frame.header_len + sh.len;
    // RFC 8446 Appendix D.4 — send at most one compatibility CCS. The HRR
    // path already sent it after ClientHello1.
    if (ch.legacy_session_id.len != 0 and self.retry_selected_group == null) {
        out_len += try appendCompatibilityChangeCipherSpec(out[out_len..]);
    }

    try self.installHandshakeKeys(
        suite,
        ch_msg,
        sh,
        &client_key_share,
        &hybrid_secret,
    );
    // RFC 8446 §4.2.10 — the client may already have 0-RTT records in flight
    // under the early traffic key even though this server declined its
    // early_data offer (no PSK selected, or the selected ticket permits no
    // early data). Skip them by trial-deprotection with the handshake key
    // until the second flight begins. The HelloRetryRequest decline variant
    // (skip all outer application_data records while waiting for ClientHello2)
    // is armed by resetEarlyDataStateForRetry at the HRR branches.
    if (ch.offered_early_data and self.early_rx == null) {
        self.early_data_skip = .trial_decrypt;
        self.early_data_skip_bytes = 0;
    }
    self.state = .wait_client_finished;
    return out[0..out_len];
}

fn appendCompatibilityChangeCipherSpec(out: []u8) server_hello.EncodeError!usize {
    if (out.len < compatibility_ccs_len) return error.BufferTooShort;
    const header: frame.Header = .init(.change_cipher_spec, 1);
    header.write(out[0..frame.header_len]);
    out[frame.header_len] = 0x01;
    return compatibility_ccs_len;
}

fn encodeHelloRetryRequest(
    self: *ServerHandshake,
    ch_msg: []const u8,
    ch: *const client_hello.Parsed,
    legacy_session_id: []const u8,
    suite: CipherSuite,
    selected_group: NamedGroup,
    out: []u8,
) (server_hello.EncodeError || RetryPskCaptureError)![]const u8 {
    const hrr = try server_hello.encodeHelloRetryRequest(
        out[frame.header_len..],
        legacy_session_id,
        suite,
        selected_group,
    );
    const header: frame.Header = .init(.handshake, @intCast(hrr.len));
    header.write(out[0..frame.header_len]);
    // Compute every fallible piece before committing any retry_* field, so a
    // failure cannot leave a half-armed HelloRetryRequest state (#160).
    const retry_psk = try captureRetryPskIdentities(ch.psk_ext, self.psk_lookup, suite);
    var out_len = frame.header_len + hrr.len;
    if (legacy_session_id.len != 0) {
        out_len += try appendCompatibilityChangeCipherSpec(out[out_len..]);
    }
    self.retry_transcript = makeRetryTranscript(suite, ch_msg, hrr);
    self.retry_ch1_digest = retryClientHelloDigest(ch);
    self.retry_psk = retry_psk;
    self.retry_selected_group = selected_group;
    return out[0..out_len];
}

fn retryClientHelloDigest(ch: *const client_hello.Parsed) RetryClientHelloDigest {
    var hash: Sha256 = .init(.{});
    retryClientHelloDigestUpdateOptional(&hash, ch.server_name);
    retryClientHelloDigestUpdate(&hash, ch.alpn_protocols);
    retryClientHelloDigestUpdate(&hash, ch.cipher_suites);
    retryClientHelloDigestUpdate(&hash, ch.signature_schemes);
    retryClientHelloDigestUpdateOptional(&hash, ch.signature_schemes_cert);
    retryClientHelloDigestUpdateOptional(&hash, ch.psk_key_exchange_modes);

    const group_info = @typeInfo(NamedGroup).@"enum";
    var groups: [group_info.field_names.len]u8 = undefined;
    inline for (group_info.field_values, 0..) |raw, index| {
        const group: NamedGroup = @fromBackingInt(raw);
        groups[index] = @intFromBool(ch.groups.contains(group));
    }
    retryClientHelloDigestUpdate(&hash, &groups);
    retryClientHelloDigestUpdate(&hash, ch.legacy_session_id);

    var digest: RetryClientHelloDigest = undefined;
    hash.final(&digest);
    return digest;
}

fn retryClientHelloDigestUpdate(hash: *Sha256, bytes: []const u8) void {
    assert(bytes.len <= std.math.maxInt(u16));
    var length: [2]u8 = undefined;
    memx.writeInt(u16, &length, @intCast(bytes.len));
    hash.update(&length);
    hash.update(bytes);
}

fn retryClientHelloDigestUpdateOptional(hash: *Sha256, bytes: ?[]const u8) void {
    const presence: [1]u8 = .{@intFromBool(bytes != null)};
    hash.update(&presence);
    retryClientHelloDigestUpdate(hash, bytes orelse &.{});
}

/// Errors from walking a pre_shared_key offer list. Explicit rather
/// than composed from `client_hello.PskOfferIter.Error` so a new iterator
/// error surfaces as a compile error here, not a silent gap (ziglint Z015
/// does not follow composed public aliases).
const RetryPskCaptureError = error{
    InvalidExtensionLength,
    InvalidVectorLength,
    UnexpectedEof,
    /// ClientHello1 offers more PSK identities than
    /// max_retry_psk_identities and the server must retain them across a
    /// HelloRetryRequest (RFC 8446 §4.1.2). Bounded admission: the engine's
    /// retention is fixed-capacity and allocation-free, so the handshake is
    /// refused rather than silently degrading. Maps to handshake_failure.
    TooManyPskIdentities,
};
const RetryPskContinuityError = RetryPskCaptureError || error{IllegalParameter};

fn retryPskFingerprint(identity: []const u8) RetryPskFingerprint {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(identity, &digest, .{});
    return digest[0..16].*; // truncated SHA-256, see RetryPskFingerprint
}

/// Retain ClientHello1's PSK identity continuity metadata for ClientHello2
/// validation (RFC 8446 §4.1.2). `hrr_suite` is the cipher suite carried in
/// the HelloRetryRequest; the client may drop only identities whose PSK
/// hash conflicts with it. See RetryPskRetention for how the hash is
/// determined for lookup-resolved and unknown identities.
///
/// `lookup` is called here for every offered identity even though
/// selectPskWithTranscript already called it during ClientHello1 PSK
/// selection (and will call it again for ClientHello2): PskLookup
/// implementations must tolerate repeated calls for the same identity
/// within a handshake and stay side-effect-free.
fn captureRetryPskIdentities(
    psk_ext: ?[]const u8,
    lookup: ?PskLookup,
    hrr_suite: CipherSuite,
) RetryPskCaptureError!RetryPskCapture {
    const ext = psk_ext orelse return .none;
    var identities: buffer.Array(RetryPskIdentity, max_retry_psk_identities) = .empty;
    var iter = try client_hello.PskOfferIter.init(ext);
    while (try iter.next()) |offer| {
        const entry: RetryPskIdentity = .{
            .fingerprint = retryPskFingerprint(offer.identity),
            .retention = retryPskRetention(offer, lookup, hrr_suite),
        };
        // Bounded admission: exceeding the fixed capacity refuses the
        // ClientHello1 instead of degrading the §4.1.2 continuity rule.
        identities.append(entry) catch return error.TooManyPskIdentities;
    }
    return .{ .identities = identities };
}

/// Removal rule for one ClientHello1 identity under the HelloRetryRequest
/// cipher suite. Lookup-resolved identities carry the hash of the entry's
/// cipher suite. For identities the lookup cannot resolve, the binder
/// length is the hash output of the PSK's cipher suite (RFC 8446
/// §4.2.11.2: the binder is an HMAC over the transcript hash,
/// Finished-style), so a binder matching the HRR suite's hash length claims
/// a compatible hash and the identity must be retained; any other length
/// claims a different hash family — no binder of that length can verify
/// under the HRR suite anyway — so the identity may be dropped.
fn retryPskRetention(
    offer: client_hello.PskOffer,
    lookup: ?PskLookup,
    hrr_suite: CipherSuite,
) RetryPskRetention {
    if (lookup) |l| {
        if (l.lookup(l.context, offer.identity)) |psk| {
            return if (psk.cipher_suite.hash() == hrr_suite.hash())
                .must_retain
            else
                .may_remove;
        }
    }
    const hrr_hash_len: usize = switch (hrr_suite.hash()) {
        .sha256 => Sha256.digest_length,
        .sha384 => Sha384.digest_length,
    };
    return if (offer.binder.len == hrr_hash_len) .must_retain else .may_remove;
}

/// RFC 8446 §4.1.2 — validate ClientHello2's pre_shared_key identities
/// against the ClientHello1 metadata captured at HelloRetryRequest time.
/// The identity list must be ClientHello1's, in offer order, minus identities
/// the server proved droppable (hash-incompatible per lookup entry or
/// binder length). Ages and binders are not compared: §4.1.2 permits
/// recomputing them. Addition, replacement, reordering, and dropping a
/// must-retain identity are all illegal_parameter.
fn enforceRetryPskContinuity(
    self: *const ServerHandshake,
    ch: *const client_hello.Parsed,
) RetryPskContinuityError!void {
    switch (self.retry_psk) {
        .none => if (ch.psk_ext != null) return error.IllegalParameter,
        .identities => |identities| {
            const retained = identities.constSlice();
            var next_index: usize = 0;
            if (ch.psk_ext) |ext| {
                var iter = try client_hello.PskOfferIter.init(ext);
                while (try iter.next()) |offer| {
                    const fingerprint = retryPskFingerprint(offer.identity);
                    // Advance past ClientHello1 identities this offer skips:
                    // each skipped identity was dropped and must be droppable.
                    while (next_index < retained.len and
                        !mem.eql(u8, &retained[next_index].fingerprint, &fingerprint))
                    {
                        if (retained[next_index].retention == .must_retain)
                            return error.IllegalParameter;
                        next_index += 1;
                    }
                    // No remaining ClientHello1 identity matches: this
                    // identity was added or substituted.
                    if (next_index == retained.len) return error.IllegalParameter;
                    next_index += 1;
                }
            }
            // Identities left over after the last match were dropped.
            while (next_index < retained.len) : (next_index += 1) {
                if (retained[next_index].retention == .must_retain)
                    return error.IllegalParameter;
            }
        },
    }
}

fn makeRetryTranscript(
    suite: CipherSuite,
    ch_msg: []const u8,
    hrr_msg: []const u8,
) RetryTranscript {
    return switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => blk: {
            var ch1_hash: [Sha256.digest_length]u8 = undefined;
            Sha256.hash(ch_msg, &ch1_hash, .{});
            const synthetic = transcript_util.messageHashSynthetic(Sha256.digest_length, ch1_hash);
            var transcript: Sha256 = .init(.{});
            transcript.update(&synthetic);
            transcript.update(hrr_msg);
            break :blk .{ .sha256 = transcript };
        },
        .aes_256_gcm_sha384 => blk: {
            var ch1_hash: [Sha384.digest_length]u8 = undefined;
            Sha384.hash(ch_msg, &ch1_hash, .{});
            const synthetic = transcript_util.messageHashSynthetic(Sha384.digest_length, ch1_hash);
            var transcript: Sha384 = .init(.{});
            transcript.update(&synthetic);
            transcript.update(hrr_msg);
            break :blk .{ .sha384 = transcript };
        },
    };
}

fn installHandshakeKeys(
    self: *ServerHandshake,
    suite: CipherSuite,
    ch_msg: []const u8,
    sh_msg: []const u8,
    client_key_share: *const ClientKeyShare,
    hybrid_secret: *const buffer.Array(u8, hybrid_kex.max_shared_secret_len),
) (error{ IdentityElement, LibcryptoFailed } || aead.Error)!void {
    var dhe: [80]u8 = undefined;
    const dhe_len: usize = switch (client_key_share.*) {
        .x25519 => |public_key| blk: {
            try x25519.sharedSecret(self.keypairs.x25519.secret_key, public_key, dhe[0..32]);
            break :blk @as(usize, 32);
        },
        .secp256r1 => |public_key| blk: {
            try p256.sharedSecret(self.keypairs.p256.secret_key, public_key, dhe[0..32]);
            break :blk @as(usize, 32);
        },
        .secp384r1 => |public_key| blk: {
            const keypair = if (self.keypairs.p384) |*pair| pair else unreachable;
            try p384.sharedSecret(keypair.secret_key, public_key, dhe[0..48]);
            break :blk @as(usize, 48);
        },
        // RFC 10024 §4.3 — use the precomputed combined shared secret.
        .kem => blk: {
            const secret = hybrid_secret.constSlice();
            if (secret.len == 0) return error.LibcryptoFailed;
            @memcpy(dhe[0..secret.len], secret);
            break :blk secret.len;
        },
    };
    defer std.crypto.secureZero(u8, dhe[0..dhe_len]);
    const psk: ?[]const u8 = if (self.selected_psk) |sp| sp.psk else null;
    switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
            var transcript: Sha256 = if (self.retry_transcript) |rt| switch (rt) {
                .sha256 => |t| t,
                .sha384 => unreachable,
            } else .init(.{});
            transcript.update(ch_msg);
            transcript.update(sh_msg);
            try self.installHandshakeArm(.sha256, transcript, suite, dhe[0..dhe_len], psk);
        },
        .aes_256_gcm_sha384 => {
            var transcript: Sha384 = if (self.retry_transcript) |rt| switch (rt) {
                .sha256 => unreachable,
                .sha384 => |t| t,
            } else .init(.{});
            transcript.update(ch_msg);
            transcript.update(sh_msg);
            try self.installHandshakeArm(.sha384, transcript, suite, dhe[0..dhe_len], psk);
        },
    }
    self.retry_transcript = null;
    self.retry_ch1_digest = null;
    self.retry_psk = .none;
    self.retry_selected_group = null;
}

/// RFC 8446 §7.1 — derive every secret rooted at the ServerHello
/// transcript, and install the arm and both handshake record layers. The
/// handshake secret is keyed once for both traffic secrets, and each traffic
/// secret once for its finished key, write key, and IV (#138).
fn installHandshakeArm(
    self: *ServerHandshake,
    comptime tag: @typeInfo(Suite).@"union".tag_type.?,
    transcript: @FieldType(@FieldType(Suite, @tagName(tag)), "transcript"),
    aead_key: CipherSuite,
    dhe: []const u8,
    psk: ?[]const u8,
) aead.Error!void {
    const H = @FieldType(Suite, @tagName(tag)).Hkdf;
    var arm = @FieldType(Suite, @tagName(tag)).init(transcript, aead_key);
    arm.handshake_secret = H.handshakeSecretFor(psk, dhe);
    errdefer arm.secureZero();
    const th: H.TranscriptHash = .init(transcript.peek());
    var handshake_key: H.Keyed = .init(&arm.handshake_secret.data);
    defer handshake_key.secureZero();
    var client_secret = H.deriveSecretKeyed(&handshake_key, "c hs traffic", &th);
    defer client_secret.secureZero();
    var server_secret = H.deriveSecretKeyed(&handshake_key, "s hs traffic", &th);
    defer server_secret.secureZero();
    if (self.traffic_secret_storage) |keep| keep.setHandshake(
        client_secret.data[0..H.prk_len],
        server_secret.data[0..H.prk_len],
    );
    var rx = try H.makeRecordLayerAndFinishedKey(
        aead_key,
        client_secret,
        &arm.client_finished_key,
    );
    errdefer rx.deinit();
    const tx = try H.makeRecordLayerAndFinishedKey(
        aead_key,
        server_secret,
        &arm.server_finished_key,
    );
    self.suite_state = @unionInit(Suite, @tagName(tag), arm);
    arm.secureZero();
    self.rx = rx;
    self.tx = tx;
}

// Test-only helper for anonymous handshakes. Keep private: TLS server callers
// must use sendAuthenticatedFlight() so CertificateVerify binds the server's
// identity into the transcript. RFC 8446 §4.3.1, §4.4.4.
fn sendAnonymousFlightForTest(self: *ServerHandshake, out: []u8) FlightError![]const u8 {
    assert(self.state == .wait_client_finished);
    assert(!self.server_flight_sent);
    self.server_flight_sent = true;
    var plaintext: [256]u8 = undefined;
    const flight = try self.encodeEncryptedExtensionsFinished(&plaintext);
    return self.encryptServerFlight(flight, out);
}

// RFC 8446 §4.4.2 — when the server selected a PSK, its authentication
// messages are omitted. The resumed flight is EncryptedExtensions, Finished.
fn encodeEncryptedExtensionsFinished(
    self: *ServerHandshake,
    plaintext: []u8,
) FlightError![]const u8 {
    var pos: usize = 0;
    const ee = encrypted_extensions.encodeWithExtensions(
        plaintext[pos..],
        self.selected_alpn,
        self.early_rx != null,
        self.extra_extensions,
    ) catch |err| return switch (err) {
        error.BufferTooShort => error.BufferTooShort,
        error.EmptyAlpnProtocol, error.AlpnProtocolTooLong => error.BufferTooShort,
        else => error.BufferTooShort,
    };
    self.suite_state.update(ee);
    pos += ee.len;

    switch (self.suite_state) {
        inline .sha256, .sha384 => |*s| {
            const th = s.transcript.peek();
            const fin = try finished.encode(
                @TypeOf(s.transcript),
                plaintext[pos..],
                &s.server_finished_key.data,
                &th,
            );
            s.transcript.update(fin);
            const fin_th = s.transcript.peek();
            self.server_finished_hash[0..fin_th.len].* = fin_th;
            self.server_finished_hash_len = @intCast(fin_th.len);
            pos += fin.len;
        },
        else => unreachable,
    }
    return plaintext[0..pos];
}

/// Emit the encrypted server flight. A full handshake sends
/// EncryptedExtensions, Certificate, CertificateVerify, Finished; a selected
/// PSK omits Certificate and CertificateVerify as required by RFC 8446 §4.4.2.
/// The signer receives the exact TLS 1.3 CertificateVerify input
/// (`64*SP || context || 0 || transcript_hash`) for a full handshake.
/// Any error is terminal for this handshake because flight assembly advances
/// the transcript; send an alert when possible, then deinit.
pub fn sendAuthenticatedFlight(
    self: *ServerHandshake,
    certs_der: []const []const u8,
    signer: Signer,
    plaintext: []u8,
    out: []u8,
) FlightError![]const u8 {
    return self.sendCertificateChainFlight(.init(certs_der), signer, plaintext, out);
}

pub fn sendCertificateChainFlight(
    self: *ServerHandshake,
    chain: CertificateChain,
    signer: Signer,
    plaintext: []u8,
    out: []u8,
) FlightError![]const u8 {
    assert(self.state == .wait_client_finished);
    assert(!self.server_flight_sent);
    self.server_flight_sent = true;
    const flight = if (self.selected_psk != null)
        try self.encodeEncryptedExtensionsFinished(plaintext)
    else
        try self.encodeAuthenticatedFlight(chain, signer, plaintext);
    return self.encryptServerFlight(flight, out);
}

pub fn sendPreparedAuthenticatedFlight(
    self: *ServerHandshake,
    certs_der: []const []const u8,
    signer: Signer,
    out: []u8,
) FlightError![]const u8 {
    return self.sendPreparedCertificateChainFlight(.init(certs_der), signer, out);
}

pub fn sendPreparedCertificateChainFlight(
    self: *ServerHandshake,
    chain: CertificateChain,
    signer: Signer,
    out: []u8,
) FlightError![]const u8 {
    assert(self.state == .wait_client_finished);
    assert(!self.server_flight_sent);
    if (out.len < frame.header_len) return error.BufferTooShort;
    self.server_flight_sent = true;
    const flight = if (self.selected_psk != null)
        try self.encodeEncryptedExtensionsFinished(out[frame.header_len..])
    else
        try self.encodeAuthenticatedFlight(chain, signer, out[frame.header_len..]);
    return self.encryptPreparedServerFlight(flight.len, out);
}

pub fn sendAuthenticatedFlightBuffered(
    self: *ServerHandshake,
    certs_der: []const []const u8,
    signer: Signer,
    out: *FlightBuffer,
) FlightError![]u8 {
    const record = try self.sendPreparedCertificateChainFlight(
        .init(certs_der),
        signer,
        &out.buffer,
    );
    out.resize(@intCast(record.len));
    return out.slice();
}

/// Emit the configured server flight once it is ready. A selected PSK emits
/// EncryptedExtensions + Finished; otherwise the configured certificate and
/// signer produce the authenticated flight. Returns null before ServerHello has
/// installed handshake keys, or after the flight has already been emitted. A
/// non-null result sets the pending-write
/// latch; callers must write the returned bytes and then call completeWrite().
/// Any error is terminal for this handshake because flight assembly advances
/// the transcript; send an alert when possible, then deinit.
pub fn sendPreparedServerFlight(self: *ServerHandshake, out: []u8) FlightError!?[]const u8 {
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.state != .wait_client_finished or self.server_flight_sent) return null;
    if (self.selected_psk == null and self.server_credentials == .none)
        return error.MissingServerCredentials;
    if (out.len < frame.header_len) return error.BufferTooShort;
    self.server_flight_sent = true;
    const flight = if (self.selected_psk != null)
        try self.encodeEncryptedExtensionsFinished(out[frame.header_len..])
    else blk: {
        const selected = try self.selectConfiguredCredentials();
        break :blk try self.encodeAuthenticatedFlightValidated(
            selected.creds.chain,
            selected.creds.signer,
            selected.required_cert_schemes,
            out[frame.header_len..],
        );
    };
    const record = try self.encryptPreparedServerFlight(flight.len, out);
    self.pending_write.mark();
    return record;
}

/// Buffered variant of sendPreparedServerFlight for callers using FlightBuffer.
pub fn sendServerFlightBuffered(self: *ServerHandshake, out: *FlightBuffer) FlightError!?[]u8 {
    const record = (try self.sendPreparedServerFlight(&out.buffer)) orelse return null;
    out.resize(@intCast(record.len));
    return out.slice();
}

fn encodeAuthenticatedFlight(
    self: *ServerHandshake,
    chain: CertificateChain,
    signer: Signer,
    plaintext: []u8,
) FlightError![]const u8 {
    assert(self.state == .wait_client_finished);
    const required = try chain.requiredSignatureSchemes();
    return self.encodeAuthenticatedFlightValidated(chain, signer, required, plaintext);
}

fn encodeAuthenticatedFlightValidated(
    self: *ServerHandshake,
    chain: CertificateChain,
    signer: Signer,
    required_cert_schemes: signature.OfferedCertificateSchemes,
    plaintext: []u8,
) FlightError![]const u8 {
    assert(self.state == .wait_client_finished);
    const cv_scheme = try self.selectCertificateVerifyScheme(signer);
    if (!self.offered_cert_signature_schemes.containsAll(required_cert_schemes))
        return error.NoCommonSignatureScheme;
    var pos: usize = 0;

    const ee = encrypted_extensions.encodeWithExtensions(
        plaintext[pos..],
        self.selected_alpn,
        self.early_rx != null,
        self.extra_extensions,
    ) catch |err| return switch (err) {
        error.BufferTooShort => error.BufferTooShort,
        error.EmptyAlpnProtocol, error.AlpnProtocolTooLong => error.BufferTooShort,
        else => error.BufferTooShort,
    };
    self.suite_state.update(ee);
    pos += ee.len;

    if (self.client_auth != .none) {
        const cr = try certificate_request.encode(
            plaintext[pos..],
            capabilities.current.certificate_verify_schemes,
        );
        self.suite_state.update(cr);
        pos += cr.len;
    }

    const cert = try chain.encode(plaintext[pos..], &.{});
    self.suite_state.update(cert);
    pos += cert.len;

    const cv_ctx_len = certificate.server_certificate_verify_context.len;
    var cv_input: [cv_ctx_len + 64]u8 = undefined;
    cv_input[0..cv_ctx_len].* = certificate.server_certificate_verify_context.*;
    const transcript_hash_len: usize = switch (self.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const th = s.transcript.peek();
            @memcpy(cv_input[cv_ctx_len..][0..th.len], &th);
            break :blk th.len;
        },
        else => unreachable,
    };
    var sig_buf: [512]u8 = undefined;
    const sig = try signer.sign(
        signer.context,
        cv_input[0 .. cv_ctx_len + transcript_hash_len],
        &sig_buf,
    );
    const cv = try certificate.encodeCertificateVerify(plaintext[pos..], cv_scheme, sig);
    self.suite_state.update(cv);
    pos += cv.len;

    switch (self.suite_state) {
        inline .sha256, .sha384 => |*s| {
            const th = s.transcript.peek();
            const fin = try finished.encode(
                @TypeOf(s.transcript),
                plaintext[pos..],
                &s.server_finished_key.data,
                &th,
            );
            s.transcript.update(fin);
            // Snapshot the transcript through the server Finished for app-
            // secret derivation (RFC 8446 §7.1). The client flight that
            // follows must not perturb this hash.
            const fin_th = s.transcript.peek();
            self.server_finished_hash[0..fin_th.len].* = fin_th;
            self.server_finished_hash_len = @intCast(fin_th.len);
            pos += fin.len;
        },
        else => unreachable,
    }
    return plaintext[0..pos];
}

/// Encrypt the server flight with the handshake write key, then advance only
/// the write direction to application traffic keys. RFC 8446 §4.4.4 requires
/// every subsequent server record — specifically including client-auth
/// rejection alerts — to use application keys, while the client flight that
/// follows is still received under handshake keys.
fn encryptServerFlight(
    self: *ServerHandshake,
    plaintext: []const u8,
    out: []u8,
) FlightError![]const u8 {
    var next_tx = try self.prepareServerApplicationWriteKey();
    errdefer {
        next_tx.deinit();
        self.clearServerApplicationWriteSecret();
    }
    const record = try self.tx.encrypt(.handshake, plaintext, out);
    self.tx.deinit();
    self.tx = next_tx;
    return record;
}

fn encryptPreparedServerFlight(
    self: *ServerHandshake,
    plaintext_len: usize,
    out: []u8,
) FlightError![]const u8 {
    var next_tx = try self.prepareServerApplicationWriteKey();
    errdefer {
        next_tx.deinit();
        self.clearServerApplicationWriteSecret();
    }
    const record = try self.tx.encryptPrepared(.handshake, plaintext_len, out);
    self.tx.deinit();
    self.tx = next_tx;
    return record;
}

fn prepareServerApplicationWriteKey(self: *ServerHandshake) aead.Error!RecordLayer {
    assert(self.server_finished_hash_len != 0);
    return switch (self.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const H = @TypeOf(s.*).Hkdf;
            var app_th: H.TranscriptHash = undefined;
            @memcpy(app_th.data[0..], self.server_finished_hash[0..self.server_finished_hash_len]);
            var master = H.masterSecret(s.handshake_secret);
            defer master.secureZero();
            s.server_app_secret = H.serverApplicationTrafficSecret(master, &app_th);
            errdefer s.server_app_secret.secureZero();
            if (self.traffic_secret_storage) |keep|
                keep.setServerApplication(s.server_app_secret.data[0..H.prk_len]);
            break :blk try H.makeRecordLayer(s.aead, s.server_app_secret);
        },
        else => unreachable,
    };
}

fn clearServerApplicationWriteSecret(self: *ServerHandshake) void {
    switch (self.suite_state) {
        inline .sha256, .sha384 => |*s| s.server_app_secret.secureZero(),
        else => unreachable,
    }
}

/// Consume the client's encrypted Finished, verify it against the transcript
/// through server Finished, then install application traffic keys. RFC 8446
/// §4.4.4, §7.1.
pub fn processClientFinished(self: *ServerHandshake, record: []u8) ClientFinishedError!void {
    try self.gateClientFinished();
    const dec = try handshake.decryptProtected(&self.rx, record);
    if (dec.content_type != .handshake) return error.UnexpectedRecord;
    return self.processClientFinishedPlaintext(dec.content);
}

/// Verify a client Finished the caller already decrypted, entering the same
/// state machine as `processClientFinished` at the plaintext boundary. The
/// caller owns the record layer - QUIC delivers these bytes from CRYPTO
/// frames. RFC 8446 §4.4.4.
///
/// `plaintext` is one or more complete handshake messages starting at the
/// client's [Certificate] when client authentication is on, and ending with
/// Finished. Only the Finished that `processClientFinished` would accept is
/// valid; nothing about the state transition differs between the two entries.
pub fn processClientFinishedMessage(
    self: *ServerHandshake,
    plaintext: []const u8,
) ClientFinishedError!void {
    try self.gateClientFinished();
    return self.processClientFinishedPlaintext(plaintext);
}

/// RFC 8446 §4.5 - if the server accepted 0-RTT, the client MUST send
/// EndOfEarlyData (decrypted with early_rx) before the Finished. The
/// handleRecord path enforces this in handleWaitClientFinished; every direct
/// entry point enforces the same gate so a caller cannot accept a Finished
/// that skips EndOfEarlyData.
fn gateClientFinished(self: *ServerHandshake) ClientFinishedError!void {
    assert(self.state == .wait_client_finished);
    if (self.early_rx != null and !self.end_of_early_data_received)
        return error.UnexpectedMessage;
}

fn processClientFinishedPlaintext(
    self: *ServerHandshake,
    plaintext: []const u8,
) ClientFinishedError!void {
    assert(self.state == .wait_client_finished);
    var authenticated_leaf_der: ?[]const u8 = null;
    var hr: HandshakeReader = .init(plaintext);
    var msg = (try hr.next()) orelse return error.UnexpectedMessage;

    if (self.client_auth != .none) {
        self.client_leaf_pub_key.clear();
        self.client_cert.clear();
        if (msg.type != .certificate) return error.UnexpectedMessage;
        // The handshake-time CertificateRequest context is empty; the client
        // echoes it. RFC 8446 §4.4.2.
        const status = try certificate.parseClientCertificate(msg.raw, &.{});
        switch (status) {
            .empty => {
                if (self.client_auth == .required) return error.ClientCertificateRequired;
                self.suite_state.update(msg.raw);
                msg = (try hr.next()) orelse return error.UnexpectedMessage;
            },
            .present => {
                // Parse the chain and extract the leaf public key. The leaf
                // key is retained for CertificateVerify verification, which
                // may arrive in this same record or a later one. RFC 8446
                // §4.4.2, §4.4.3.
                const verified = try certificate.parseClientChain(
                    msg.raw,
                    &.{},
                    self.client_cert_policy,
                );
                self.client_leaf_pub_key.appendSlice(verified.pub_key) catch
                    return error.CertificateKeyTooLarge;
                authenticated_leaf_der = verified.leaf_der;
                self.suite_state.update(msg.raw);
                // Next message must be CertificateVerify.
                msg = (try hr.next()) orelse return error.UnexpectedMessage;
                if (msg.type != .certificate_verify) return error.UnexpectedMessage;
                // RFC 8446 §4.4.3 — verify the signature against the client
                // leaf public key over client_context || transcript_hash
                // (through the client Certificate, snapshotted here before CV
                // is absorbed). The scheme MUST be one the server offered in
                // the CertificateRequest (capabilities.current.certificate_
                // verify_schemes).
                switch (self.suite_state) {
                    inline .sha256, .sha384 => |*s| {
                        const th = s.transcript.peek();
                        try certificate.verifyCertificateVerify(
                            .client,
                            msg.raw,
                            self.client_leaf_pub_key.constSlice(),
                            &th,
                            capabilities.current.certificate_verify_schemes,
                        );
                    },
                    else => unreachable,
                }
                self.suite_state.update(msg.raw);
                msg = (try hr.next()) orelse return error.UnexpectedMessage;
            },
        }
    }

    if (msg.type != .finished) return error.UnexpectedMessage;
    if (try hr.next() != null) return error.UnexpectedMessage;
    if (authenticated_leaf_der) |der| {
        if (self.client_cert.buffer.len != 0 and der.len > self.client_cert.buffer.len)
            return error.ClientCertificateTooLarge;
    }
    try self.verifyClientFinished(msg.raw);
    if (authenticated_leaf_der) |der| {
        if (self.client_cert.buffer.len != 0)
            self.client_cert.retainFrom(der) catch unreachable;
    }
}

/// Verify a complete client Finished message, install application traffic
/// keys, and transition to the connected state. Called by both the normal
/// complete-Finished path and the fragmented-Finished reassembly path.
/// RFC 8446 §4.4.4, §7.1.
fn verifyClientFinished(
    self: *ServerHandshake,
    msg_raw: []const u8,
) ClientFinishedError!void {
    assert(self.state == .wait_client_finished);
    switch (self.suite_state) {
        inline .sha256, .sha384 => |*s| {
            const H = @TypeOf(s.*).Hkdf;
            const th = s.transcript.peek();
            try finished.verify(@TypeOf(s.transcript), msg_raw, &s.client_finished_key.data, &th);
            // RFC 8446 §7.1: application traffic secrets are derived from the
            // transcript through the server Finished (snapshotted when the
            // server flight was emitted), not the live transcript which now
            // includes the client flight.
            if (self.server_finished_hash_len == 0) return error.UnexpectedMessage;
            var app_th: H.TranscriptHash = undefined;
            @memcpy(app_th.data[0..], self.server_finished_hash[0..self.server_finished_hash_len]);
            var master = H.masterSecret(s.handshake_secret);
            defer master.secureZero();
            var master_key: H.Keyed = .init(&master.data);
            defer master_key.secureZero();
            s.client_app_secret = H.deriveSecretKeyed(&master_key, "c ap traffic", &app_th);
            errdefer s.client_app_secret.secureZero();
            if (self.traffic_secret_storage) |keep|
                keep.setClientApplication(s.client_app_secret.data[0..H.prk_len]);
            const next_rx = try H.makeRecordLayer(s.aead, s.client_app_secret);
            self.rx.deinit();
            self.rx = next_rx;
            s.transcript.update(msg_raw);
            const res_th: H.TranscriptHash = .init(s.transcript.peek());
            s.resumption_master = H.deriveSecretKeyed(&master_key, "res master", &res_th);
            s.resumption_master_valid = true;
            s.forgetHandshakeSecrets();
        },
        else => unreachable,
    }
    self.state = .connected;
}

pub fn handleRecord(
    self: *ServerHandshake,
    record: []u8,
    out: []u8,
) HandleError!Event {
    if (self.pending_write.isPending()) return error.PendingWrite;
    const ev: Event = switch (self.state) {
        .wait_ch => try self.handleWaitClientHello(record, out),
        .wait_client_finished => try self.handleWaitClientFinished(record),
        .connected => try handshake.serverHandleConnected(self, record, out),
        // The engine was consumed by extractEstablished. Reuse is a
        // programming error, not a protocol input.
        .extracted => unreachable,
    };
    if (ev == .write) self.pending_write.mark();
    if (ev == .key_update and ev.key_update.response != null) self.pending_write.mark();
    return ev;
}

fn handleWaitClientHello(
    self: *ServerHandshake,
    record: []u8,
    out: []u8,
) HandleError!Event {
    // If a mid-fragment error escapes (e.g. malformed record header),
    // reset reassembly state so the caller can retry with a fresh CH.
    errdefer if (self.ch_buf.len > 0) {
        self.ch_buf.clear();
        self.ch_expected = 0;
    };

    const hdr = try frame.parseHeader(record);
    if (record.len < frame.header_len + hdr.length()) return error.IncompleteRecord;

    // RFC 8446 §5.1 — non-handshake records while a ClientHello fragment is
    // pending: alerts abort the connection regardless, everything else
    // (including CCS, which would otherwise pass the HRR compatibility check)
    // is illegal mid-fragment. Reset reassembly state on every exit.
    if (self.ch_buf.len > 0 and hdr.content_type != .handshake) {
        self.ch_buf.clear();
        self.ch_expected = 0;
        if (hdr.content_type == .alert) {
            const a = try alert.parse(record[frame.header_len..][0..hdr.length()]);
            if (a.isCloseNotify()) return .closed;
            self.last_peer_alert = a;
            return error.PeerAlert;
        }
        return error.UnexpectedRecord;
    }

    return switch (hdr.content_type) {
        // RFC 8446 §5, Appendix D.4 — after HRR, clients may send a dummy CCS
        // immediately before ClientHello2; before any ClientHello it is invalid.
        .change_cipher_spec => {
            if (self.retry_transcript == null) return error.UnexpectedRecord;
            try handshake.validateChangeCipherSpec(record[frame.header_len..][0..hdr.length()]);
            return .none;
        },
        .alert => blk: {
            const a = try alert.parse(record[frame.header_len..][0..hdr.length()]);
            if (a.isCloseNotify()) break :blk .closed;
            self.last_peer_alert = a;
            break :blk error.PeerAlert;
        },
        .handshake => {
            if (hdr.length() == 0) return error.UnexpectedRecord;
            return self.handleClientHelloRecord(record, out);
        },
        // RFC 8446 §4.2.10 — after this server answered an early_data
        // ClientHello with HelloRetryRequest, 0-RTT records already in
        // flight arrive with an outer content type of application_data while
        // ClientHello2 is pending. The declining server holds no key that
        // could deprotect them, so the HRR strategy skips by outer content
        // type, bounded by the same wire-byte budget as the 1-RTT decline
        // path. ClientHello2 (the first handshake record) closes the window.
        .application_data => {
            if (self.early_data_skip != .await_client_hello2) return error.UnexpectedRecord;
            // An outer application_data payload of one AEAD tag or less
            // cannot be an encrypted TLS 1.3 record (§5.2 needs tag + inner
            // content type): malformed input, not skippable early data, so a
            // zero-length record stream cannot burn skips for free.
            if (hdr.length() <= aead.tag_len) return error.RecordTooShort;
            const skipped: u32 = @intCast(hdr.length());
            if (skipped > self.early_data_skip_limit - self.early_data_skip_bytes)
                return error.EarlyDataSkipLimitExceeded;
            self.early_data_skip_bytes += skipped;
            return .none;
        },
        else => error.UnexpectedRecord,
    };
}

/// Handle a handshake record in wait_ch state. Three paths:
/// - Fast path (common case): the record body contains the complete ClientHello
///   handshake message. Delegates to processClientHelloMessage directly.
/// - Buffering path: the record body starts a ClientHello that will span
///   multiple records. Copies bytes into ch_buf and returns .none
///   until the full message is assembled.
/// - Rejection: no caller-owned buffer was provided and the ClientHello is
///   fragmented. Returns IncompleteRecord (maps to decode_error).
/// RFC 8446 §5.1.
fn handleClientHelloRecord(
    self: *ServerHandshake,
    record: []u8,
    out: []u8,
) HandleError!Event {
    // If a mid-fragment error escapes (e.g. malformed record header),
    // reset reassembly state so the caller can retry with a fresh CH.
    errdefer if (self.ch_buf.len > 0) {
        self.ch_buf.clear();
        self.ch_expected = 0;
    };

    const hdr = try frame.parseHeader(record);
    const body = record[frame.header_len..][0..hdr.length()];

    if (self.ch_buf.len > 0) {
        if (self.ch_expected == 0) {
            // Still assembling the handshake header across records.
            // RFC 8446 §5.1 — handshake messages may be fragmented; the
            // 4-byte header itself can span records.
            const needed_header = handshake_header_len - self.ch_buf.len;
            const take_header = @min(body.len, needed_header);
            self.ch_buf.appendSlice(body[0..take_header]) catch return error.IncompleteRecord;

            if (self.ch_buf.len < handshake_header_len) return .none;

            // Header is now complete: validate type and compute expected total.
            if (self.ch_buf.constSlice()[0] != @backingInt(HandshakeType.client_hello))
                return error.UnexpectedMessage;
            const body_len_assembled = (@as(u24, self.ch_buf.constSlice()[1]) << 16) |
                (@as(u24, self.ch_buf.constSlice()[2]) << 8) |
                self.ch_buf.constSlice()[3];
            self.ch_expected = @as(usize, handshake_header_len) + @as(usize, body_len_assembled);
            if (self.ch_expected > self.ch_buf.buffer.len) return error.IncompleteRecord;

            // Buffer any remaining body bytes from this record.
            const remaining = body.len - take_header;
            const take_extra = @min(remaining, self.ch_expected - self.ch_buf.len);
            if (take_extra > 0)
                self.ch_buf.appendSliceAssumeCapacity(body[take_header..][0..take_extra]);
            if (remaining > take_extra) return error.UnexpectedMessage;
        } else {
            // Fragment in progress with known header: append continuation body.
            const needed = self.ch_expected - self.ch_buf.len;
            const take = @min(body.len, needed);
            self.ch_buf.appendSliceAssumeCapacity(body[0..take]);
            if (body.len > take) return error.UnexpectedMessage;
        }

        if (self.ch_buf.len >= self.ch_expected) {
            // Complete: process, then reset reassembly state regardless of
            // success or failure so the caller can retry with a fresh CH.
            const result = self.processClientHelloMessage(
                self.ch_buf.constSlice()[0..self.ch_expected],
                out,
            );
            self.ch_buf.clear();
            self.ch_expected = 0;
            return .{ .write = try result };
        }
        // Still need more fragments.
        return .none;
    }

    // No fragment in progress. Sniff the handshake header.
    // RFC 8446 §4 — the handshake type must be client_hello (also covers
    // ClientHello2 after HelloRetryRequest).
    if (body.len < handshake_header_len) {
        if (self.ch_buf.buffer.len == 0) return error.IncompleteRecord;
        self.ch_buf.appendSlice(body) catch return error.IncompleteRecord;
        self.ch_expected = 0; // sentinel: handshake header not yet complete
        return .none;
    }
    if (body[0] != @backingInt(HandshakeType.client_hello)) return error.UnexpectedMessage;

    const body_len = (@as(u24, body[1]) << 16) | (@as(u24, body[2]) << 8) | body[3];
    const total = @as(usize, handshake_header_len) + @as(usize, body_len);

    if (total <= body.len) {
        // Complete in one record: fast path (common case).
        return .{ .write = try self.processClientHelloMessage(body, out) };
    }

    // Fragmented ClientHello: require caller-owned storage.
    if (self.ch_buf.buffer.len == 0) return error.IncompleteRecord;
    if (total > self.ch_buf.buffer.len) return error.IncompleteRecord;

    // Start buffering for cross-record reassembly.
    self.ch_buf.appendSliceAssumeCapacity(body);
    self.ch_expected = total;
    return .none;
}

fn handleWaitClientFinished(self: *ServerHandshake, record: []u8) HandleError!Event {
    const hdr = try frame.parseHeader(record);
    if (record.len < frame.header_len + hdr.length()) return error.IncompleteRecord;
    if (self.fin_frag.len > 0 and hdr.content_type != .application_data) {
        self.fin_frag.secureClear();
        return error.UnexpectedMessage;
    }
    switch (hdr.content_type) {
        // RFC 8446 §D.4 — middlebox-compat ChangeCipherSpec is silently dropped
        // only after ClientHello and before the peer Finished.
        .change_cipher_spec => {
            try handshake.validateChangeCipherSpec(record[frame.header_len..][0..hdr.length()]);
            return .none;
        },
        .alert => return error.UnexpectedMessage,
        .application_data => {},
        .handshake => return error.UnexpectedMessage,
        else => return error.UnexpectedRecord,
    }

    // 0-RTT early data (RFC 8446 §4.2.10, §4.5): if the server accepted
    // 0-RTT (early_rx installed) and has not yet received EndOfEarlyData,
    // records MUST be under the early traffic key. Once EndOfEarlyData is
    // received, all subsequent records are under the handshake key.
    // We do NOT fall through to the handshake key on early_rx failure: that
    // would corrupt the record buffer (decrypt is in-place) and the client
    // is required to send EndOfEarlyData before any handshake-key record.
    if (self.early_rx) |*early_rx| {
        if (!self.end_of_early_data_received) {
            const early_dec = try handshake.decryptProtected(early_rx, record);
            switch (early_dec.content_type) {
                .application_data => {
                    // RFC 8446 §4.2.10: reject early data exceeding the
                    // ticket's max_early_data_size.
                    if (self.early_data_limit) |limit| {
                        const content_len: u32 = @intCast(early_dec.content.len);
                        if (content_len > limit - self.early_data_received)
                            return error.UnexpectedMessage;
                        self.early_data_received += content_len;
                    }
                    self.post_handshake_count = 0;
                    return .{ .application_data = early_dec.content };
                },
                // RFC 8446 §4.5 — EndOfEarlyData is a handshake message
                // encrypted under the client_early_traffic_secret. The
                // server MUST receive it before the client Finished when it
                // accepted 0-RTT. Servers MUST NOT send this message.
                .handshake => {
                    if (early_dec.content.len != 4) return error.UnexpectedMessage;
                    if (early_dec.content[0] != @backingInt(HandshakeType.end_of_early_data))
                        return error.UnexpectedMessage;
                    // Body is empty: the 3-byte length field MUST be zero.
                    if (early_dec.content[1] != 0 or
                        early_dec.content[2] != 0 or
                        early_dec.content[3] != 0) return error.UnexpectedMessage;
                    // Absorb EndOfEarlyData into the transcript (§4.5).
                    self.suite_state.update(early_dec.content);
                    self.end_of_early_data_received = true;
                    // RFC 8446 §7.1 — the client_early_traffic_secret is
                    // only valid until EndOfEarlyData is received. Zero and
                    // drop the early receive key at the key-change boundary
                    // so the cryptographically-dead key does not linger.
                    early_rx.deinit();
                    self.early_rx = null;
                    return .none;
                },
                else => return error.UnexpectedMessage,
            }
        }
    }

    // RFC 8446 §4.2.10 — when this server declined the client's early_data
    // offer, 0-RTT records already in flight fail deprotection under the
    // handshake traffic key. Trial-deprotect each application_data record:
    // discard failures up to the configured ciphertext-byte budget; the first
    // record that deprotects is the start of the client's second flight and
    // ends skip mode for good. A failed trial does not advance the receive
    // sequence (§5.2) or disturb the AEAD context, so later records
    // deprotect with the same sequence number. The failed record's buffer is
    // backend-owned failure output and is discarded unread.
    if (self.early_data_skip == .trial_decrypt) {
        const dec = handshake.decryptProtected(&self.rx, record) catch |err| switch (err) {
            error.AuthenticationFailed => {
                const skipped: u32 = @intCast(hdr.length());
                if (skipped > self.early_data_skip_limit - self.early_data_skip_bytes)
                    return error.EarlyDataSkipLimitExceeded;
                self.early_data_skip_bytes += skipped;
                return .none;
            },
            else => {
                if (self.fin_frag.len > 0) self.fin_frag.secureClear();
                return err;
            },
        };
        self.early_data_skip = .off;
        return self.handleClientFlightRecord(dec);
    }

    const dec = handshake.decryptProtected(&self.rx, record) catch |err| {
        if (self.fin_frag.len > 0) self.fin_frag.secureClear();
        return err;
    };
    return self.handleClientFlightRecord(dec);
}

/// Dispatch one deprotected client-flight record (wait_client_finished).
/// Shared by the plain handshake-key path and the §4.2.10 skip-mode trial
/// path so both enforce identical flight framing and transcript rules.
fn handleClientFlightRecord(
    self: *ServerHandshake,
    dec: RecordLayer.DecryptedRecord,
) HandleError!Event {

    // RFC 8446 §5.1 — if a Finished fragment is pending and the inner
    // content type is not handshake, reject with UnexpectedMessage.
    // This catches interleaved alerts and application data.
    if (self.fin_frag.len > 0 and dec.content_type != .handshake) {
        self.fin_frag.secureClear();
        return error.UnexpectedMessage;
    }

    return switch (dec.content_type) {
        .handshake => blk: {
            if (dec.content.len == 0) {
                self.fin_frag.secureClear();
                return error.UnexpectedMessage;
            }
            // Buffer the plaintext and reassemble the client flight
            // (Certificate [+ CertificateVerify] + Finished, or just Finished
            // when client auth is off). RFC 8446 §4.4, §5.1.
            self.fin_frag.appendSlice(dec.content) catch {
                self.fin_frag.secureClear();
                return error.UnexpectedMessage;
            };

            const fragment = self.fin_frag.constSlice();
            if (fragment.len < handshake_header_len) break :blk .none;

            // Walk complete handshake messages; stop at the first partial or
            // trailing byte after the last complete message.
            var hr: HandshakeReader = .init(fragment);
            var saw_finished = false;
            while (true) {
                const maybe_msg = hr.next() catch |err| switch (err) {
                    // Partial message: more fragments needed. If we already saw
                    // a Finished, a trailing partial is illegal.
                    error.UnexpectedEof => {
                        if (saw_finished) {
                            self.fin_frag.secureClear();
                            return error.UnexpectedMessage;
                        }
                        break :blk .none;
                    },
                };
                const msg = maybe_msg orelse {
                    // Buffer fully drained. If no Finished yet, wait for more.
                    if (!saw_finished) break :blk .none;
                    break;
                };
                // Only the client-flight messages are valid here. A KeyUpdate
                // or any other handshake message during wait_client_finished
                // is rejected. RFC 8446 Appendix A.2.
                switch (msg.type) {
                    .certificate, .certificate_verify => {},
                    .finished => saw_finished = true,
                    else => {
                        self.fin_frag.secureClear();
                        return error.UnexpectedMessage;
                    },
                }
                // After a Finished, nothing else may follow in the flight.
                if (saw_finished) {
                    const extra = hr.next() catch {
                        self.fin_frag.secureClear();
                        return error.UnexpectedMessage;
                    };
                    if (extra != null) {
                        self.fin_frag.secureClear();
                        return error.UnexpectedMessage;
                    }
                    break;
                }
            }
            if (!saw_finished) break :blk .none; // still partial: wait for more

            // Complete client flight: validate Certificate [+ CV] + Finished.
            // Reset before processing, wipe after: `flight` borrows the
            // bytes until processClientFinishedPlaintext returns.
            const flight = fragment;
            self.fin_frag.clear();
            defer std.crypto.secureZero(u8, self.fin_frag.buffer[0..flight.len]);
            try self.processClientFinishedPlaintext(flight);
            break :blk .none;
        },
        .alert => blk: {
            const a = try alert.parse(dec.content);
            if (a.isCloseNotify()) break :blk .closed;
            self.last_peer_alert = a;
            break :blk error.PeerAlert;
        },
        else => error.UnexpectedRecord,
    };
}

/// Process one connected-state record without touching TX state or the
/// pending-write latch. The caller owns any KeyUpdate response. This permits a
/// full-duplex driver to continue RX while a TX record drains. RFC 8446 §4.6.3.
pub fn receiveRecord(self: *ServerHandshake, record: []u8) ReceiveError!ReceiveEvent {
    assert(self.state == .connected);
    return handshake.serverReceiveRecord(self, record);
}

/// Process one complete record already decrypted by Linux kTLS. Call exactly
/// once per `TLS_GET_RECORD_TYPE` result; the record boundary is security-
/// relevant for KeyUpdate. The kernel owns record sequence advancement.
pub fn receiveKtlsRecord(
    self: *ServerHandshake,
    content_type: frame.ContentType,
    content: []u8,
) ReceiveError!ReceiveEvent {
    assert(self.state == .connected);
    return handshake.serverReceivePlaintext(self, content_type, content);
}

pub fn sendKeyUpdate(
    self: *ServerHandshake,
    out: []u8,
    request: KeyUpdateRequest,
) SendError![]const u8 {
    return handshake.sendKeyUpdate(.server, self, out, request);
}

/// Advance server TX after Linux kTLS has accepted a KeyUpdate control record
/// under the old key. `request` must match that record; a not-requested update
/// satisfies any owed response. Install `txKtlsInfo()` before any later send.
pub fn ratchetKtlsTx(
    self: *ServerHandshake,
    request: KeyUpdateRequest,
) SendError!void {
    return handshake.ratchetKtlsTx(.server, self, request);
}

pub fn sendAlert(
    self: *ServerHandshake,
    description: alert.Description,
    out: []u8,
) AlertError![]const u8 {
    if (self.pending_write.isPending()) return error.PendingWrite;
    const record: []const u8 = switch (self.state) {
        // RFC 8446 §6 — alerts before handshake protection are plaintext.
        .wait_ch => blk: {
            var msg: [2]u8 = undefined;
            const level: alert.Level = if (description == .close_notify) .warning else .fatal;
            _ = alert.encode(&msg, level, description) catch unreachable;
            break :blk try alert.plaintextRecord(&msg, out);
        },
        .wait_client_finished, .connected => try handshake.sendEstablishedAlert(
            self,
            description,
            out,
        ),
        // The engine was consumed by extractEstablished.
        .extracted => unreachable,
    };
    self.pending_write.mark();
    return record;
}

/// Serialize and encrypt one prepared NewSessionTicket under the current
/// application traffic keys. The caller must write the returned record and call
/// `completeWrite()` before sending another record or transferring TX to kTLS.
/// Tickets emitted here never advertise 0-RTT. An embedder that opts its own
/// PskLookup entries into 0-RTT (PskEntry.max_early_data_size) gets
/// engine-enforced RFC 8446 §4.2.10 first-identity, exact cipher-suite, and
/// ALPN equality, but must supply the issuing connection's ALPN in
/// PskEntry.alpn and enforce the §4.2.10 ticket-age and anti-replay
/// obligations itself.
///
/// The caller owns the opaque identity and all storage, expiration, rotation,
/// replay, random `ticket_age_add`, resumption-chain, and client-auth continuity
/// policy. `params.ticket` must not alias `out`. RFC 8446 §4.6.1.
pub fn sendNewSessionTicket(
    self: *ServerHandshake,
    prepared: *const TicketPsk,
    params: TicketParams,
    out: []u8,
) TicketSendError![]const u8 {
    assert(self.state == .connected);
    if (self.tx_owner == .kernel) return error.KtlsTxActive;
    if (self.ticket_compatibility != .psk_dhe_ke)
        return error.IncompatiblePskModes;
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.key_update_obligation == .response_owed)
        return error.PendingKeyUpdateResponse;
    const nonce = switch (self.ticket_nonce_state) {
        .prepared => |ticket_nonce| ticket_nonce,
        .next => return error.InvalidTicketPsk,
    };
    if (prepared.ticket_nonce[0] != nonce) return error.InvalidTicketPsk;
    if (params.ticket.len > max_ticket_identity_len) return error.TicketTooLong;
    if (out.len < RecordLayer.overhead) return error.BufferTooShort;

    const plaintext_capacity = out.len - RecordLayer.overhead;
    const msg = try NewSessionTicket.encode(
        out[frame.header_len..][0..plaintext_capacity],
        .{
            .ticket_lifetime = params.ticket_lifetime,
            .ticket_age_add = params.ticket_age_add,
            .ticket_nonce = &prepared.ticket_nonce,
            .ticket = params.ticket,
        },
    );
    const record = try self.tx.encryptPrepared(.handshake, msg.len, out);
    self.ticket_nonce_state = .{ .next = nonce + 1 };
    self.pending_write.mark();
    return record;
}

pub fn sendApplicationData(
    self: *ServerHandshake,
    plaintext: []const u8,
    out: []u8,
) SendError![]u8 {
    return handshake.sendApplicationData(self, plaintext, out);
}

pub fn sendPreparedApplicationData(
    self: *ServerHandshake,
    plaintext_len: usize,
    out: []u8,
) SendError![]u8 {
    return handshake.sendPreparedApplicationData(self, plaintext_len, out);
}

/// Export the current server-write traffic key epoch for caller-owned kTLS TX
/// setup. Every userspace-encrypted record, including each NewSessionTicket,
/// must be written and completed before this snapshot is taken.
pub fn txKtlsInfo(self: *const ServerHandshake) RecordLayer.KtlsInfo {
    assert(self.state == .connected);
    return self.tx.ktlsInfo();
}

/// Record that kTLS owns the TX record layer. Call only after successful TLS_TX
/// installation; NewSessionTicket emission then fails with `error.KtlsTxActive`.
pub fn markKtlsTxInstalled(self: *ServerHandshake) KtlsTxTransferError!void {
    assert(self.state == .connected);
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.key_update_obligation == .response_owed)
        return error.PendingKeyUpdateResponse;
    if (self.ticket_nonce_state == .prepared) return error.PendingTicket;
    self.tx_owner = .kernel;
}

/// Export the current client-write traffic key epoch for caller-owned kTLS RX setup.
pub fn rxKtlsInfo(self: *const ServerHandshake) RecordLayer.KtlsInfo {
    assert(self.state == .connected);
    return self.rx.ktlsInfo();
}

pub fn receiveApplicationData(self: *ServerHandshake, record: []u8) ReceiveError![]const u8 {
    assert(self.state == .connected);
    if (self.ku_frag.len != 0) return error.UnexpectedRecord;
    const dec = try handshake.decryptProtected(&self.rx, record);
    if (dec.content_type != .application_data) return error.UnexpectedRecord;
    return dec.content;
}

fn chooseSuite(self: *const ServerHandshake, ch: client_hello.Parsed) ?CipherSuite {
    for (self.supported_suites) |suite| {
        if (capabilities.supportsCipherSuite(suite) and ch.offersSuite(suite)) return suite;
    }
    return null;
}

/// RFC 8446 §4.4.3 — intersect the client's offer with the one scheme this
/// credential signs. No match is a negotiation failure, not a signing failure.
fn selectCertificateVerifyScheme(
    self: *const ServerHandshake,
    signer: Signer,
) error{NoCommonSignatureScheme}!SignatureScheme {
    if (!self.offered_signature_schemes.contains(signer.scheme))
        return error.NoCommonSignatureScheme;
    return signer.scheme;
}

const SelectedCredentials = struct {
    creds: Credentials,
    required_cert_schemes: signature.OfferedCertificateSchemes,
};

const SelectCredentialsError =
    CredentialError || error{ MissingServerCredentials, NoCommonSignatureScheme };

/// RFC 8446 §4.2.3, §4.4.2.2, §4.4.3 — select the first configured credential
/// whose CertificateVerify scheme and certificate-chain signature algorithms
/// both satisfy the client's offers.
fn selectConfiguredCredentials(
    self: *const ServerHandshake,
) SelectCredentialsError!SelectedCredentials {
    switch (self.server_credentials) {
        .none => return error.MissingServerCredentials,
        .single => |creds| {
            if (!self.offered_signature_schemes.contains(creds.signer.scheme))
                return error.NoCommonSignatureScheme;
            if (!self.offered_cert_signature_schemes.containsAll(self.single_cert_schemes))
                return error.NoCommonSignatureScheme;
            return .{ .creds = creds, .required_cert_schemes = self.single_cert_schemes };
        },
        .list => |candidates| {
            if (candidates.len == 0) return error.MissingServerCredentials;
            for (candidates) |candidate| {
                const required = try candidate.chain.requiredSignatureSchemes();
                if (!self.offered_signature_schemes.contains(candidate.signer.scheme)) continue;
                if (!self.offered_cert_signature_schemes.containsAll(required)) continue;
                return .{ .creds = candidate, .required_cert_schemes = required };
            }
            return error.NoCommonSignatureScheme;
        },
    }
}

// Test fixture accessors. Wrapped in functions so the @import of
// fixtures is never analyzed unless a test actually calls these —
// the published tarball doesn't include the fixtures module.
// Issue #66.
fn testCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.server_cert_der;
}
fn serverEcdsaCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.server_ecdsa_cert_der;
}
fn serverEcdsaScalar() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.server_ecdsa_scalar;
}
fn serverRsaPssCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.rsa_pss_cert_der;
}
fn serverRsaPssSignedCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.rsa_pss_signed_cert_der;
}
fn serverRsaPssKeyPem() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return f.rsa_pss_key_pem;
}
fn clientEcdsaCertDer() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.client_ecdsa_cert_der;
}
fn clientEcdsaScalar() []const u8 {
    // ziglint-ignore: Z028, Z007
    const f = @import("fixtures");
    return &f.client_ecdsa_scalar;
}

/// First hybrid group this backend supports that can force a HelloRetryRequest
/// (advertised in supported_groups without an initial client key_share). Used
/// by the §4.2.10 HRR decline tests; the classical groups cannot force HRR
/// from the real client engine because it always sends shares for them.
fn firstSupportedHrrTriggerGroup() ?NamedGroup {
    const candidates = [_]NamedGroup{ .x25519_mlkem768, .secp256r1_mlkem768 };
    for (candidates) |group| {
        if (capabilities.supportsHybridGroup(.server, group)) return group;
    }
    return null;
}
const test_p256_seed_a = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
    "101112131415161718191a1b1c1d1e1f");
const test_p256_seed_b = stdx.fmt.comptimeHex("202122232425262728292a2b2c2d2e2f" ++
    "303132333435363738393a3b3c3d3e3f");
const test_p384_seed_a = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
    "101112131415161718191a1b1c1d1e1f" ++
    "202122232425262728292a2b2c2d2e2f");
const test_p384_seed_b = stdx.fmt.comptimeHex("303132333435363738393a3b3c3d3e3f" ++
    "404142434445464748494a4b4c4d4e4f" ++
    "505152535455565758595a5b5c5d5e5f");

fn clientHelloWithKeyShareGroup(
    out: []u8,
    client_hello_msg: []const u8,
    group: u16,
) []const u8 {
    @memcpy(out[0..client_hello_msg.len], client_hello_msg);
    var i: usize = 0;
    while (i + 9 < client_hello_msg.len) : (i += 1) {
        // key_share extension: type 0x0033, then its two length fields. The
        // entry's group id sits six bytes in, whichever group the flight
        // carries.
        if (out[i] == 0x00 and out[i + 1] == 0x33 and out[i + 2] == 0x00) {
            out[i + 6] = @truncate(group >> 8);
            out[i + 7] = @truncate(group);
            return out[0..client_hello_msg.len];
        }
    }
    unreachable;
}

fn clientHelloWithP256KeyShare(
    out: []u8,
    client_hello_msg: []const u8,
    public_key: p256.PublicKey,
) []const u8 {
    // An approved-only build's first flight already carries a P-256 share, so
    // there is no X25519 entry to widen.
    if (comptime !root.capabilities.supportsGroup(.client, .x25519)) {
        @memcpy(out[0..client_hello_msg.len], client_hello_msg);
        return out[0..client_hello_msg.len];
    }
    @memcpy(out[0..client_hello_msg.len], client_hello_msg);
    var i: usize = 0;
    while (i + 4 < client_hello_msg.len) : (i += 1) {
        if (out[i] == 0x00 and out[i + 1] == 0x0a and out[i + 2] == 0x00 and out[i + 3] == 0x04) {
            out[i + 6] = 0x00;
            out[i + 7] = @intCast(@backingInt(NamedGroup.secp256r1));
            break;
        }
    } else unreachable;

    i = 0;
    while (i + 4 < client_hello_msg.len) : (i += 1) {
        if (out[i] == 0x00 and out[i + 1] == 0x33 and
            out[i + 2] == 0x00 and out[i + 3] == 0x26) break;
    } else unreachable;

    const old_total: usize = 4 + 0x26;
    const new_ext_len: u16 = 2 + 2 + 2 + p256.public_length;
    const new_total: usize = 4 + new_ext_len;
    const delta = new_total - old_total;
    const tail_src = i + old_total;
    @memmove(
        out[tail_src + delta .. client_hello_msg.len + delta],
        out[tail_src..client_hello_msg.len],
    );
    out[i..][0..10].* = .{
        0x00, 0x33,
        0x00, @intCast(new_ext_len),
        0x00, @intCast(2 + 2 + p256.public_length),
        0x00, @intCast(@backingInt(NamedGroup.secp256r1)),
        0x00, @intCast(p256.public_length),
    };
    @memcpy(out[i + 10 ..][0..p256.public_length], &public_key.data);

    const new_len = client_hello_msg.len + delta;
    const body_len: u24 = @intCast(new_len - handshake_header_len);
    out[1] = @truncate(body_len >> 16);
    out[2] = @truncate(body_len >> 8);
    out[3] = @truncate(body_len);
    const extensions_len_offset = clientHelloExtensionsLenOffset(out[0..new_len]);
    const ext_len = memx.readInt(u16, out[extensions_len_offset..][0..2]);
    memx.writeInt(u16, out[extensions_len_offset..][0..2], ext_len + @as(u16, @intCast(delta)));
    return out[0..new_len];
}

fn clientHelloExtensionsLenOffset(client_hello_msg: []const u8) usize {
    var offset: usize = handshake_header_len + 2 + 32;
    offset += 1 + client_hello_msg[offset];
    const suites_len = memx.readInt(u16, client_hello_msg[offset..][0..2]);
    offset += 2 + suites_len;
    offset += 1 + client_hello_msg[offset];
    return offset;
}

fn patchClientHelloKeyShareGroup(client_hello_msg: []u8, group: u16) void {
    var i: usize = 0;
    while (i + 9 < client_hello_msg.len) : (i += 1) {
        if (client_hello_msg[i] == 0x00 and client_hello_msg[i + 1] == 0x33) {
            client_hello_msg[i + 6] = @truncate(group >> 8);
            client_hello_msg[i + 7] = @truncate(group);
            return;
        }
    }
    unreachable;
}

fn compatibilityClientHello(
    out: []u8,
    client_hello_msg: []const u8,
    session_id: []const u8,
) []const u8 {
    assert(session_id.len <= 32);
    const session_id_len_offset = 38; // header(4) + legacy_version(2) + random(32)
    const session_id_offset = session_id_len_offset + 1;
    const compat_len = client_hello_msg.len + session_id.len;
    @memcpy(out[0..session_id_offset], client_hello_msg[0..session_id_offset]);
    @memcpy(out[session_id_offset..][0..session_id.len], session_id);
    @memcpy(
        out[session_id_offset + session_id.len .. compat_len],
        client_hello_msg[session_id_offset..],
    );
    out[session_id_len_offset] = @intCast(session_id.len);
    const body_len: u24 = @intCast(compat_len - handshake_header_len);
    out[1] = @truncate(body_len >> 16);
    out[2] = @truncate(body_len >> 8);
    out[3] = @truncate(body_len);
    return out[0..compat_len];
}

fn testConfig(keypair: x25519.KeyPair) !Config {
    var keypairs: KeyPairs = try .init(keypair);
    keypairs.p256 = try .generateDeterministic(.init(@splat(0x54)));
    return .{ .keypairs = keypairs, .random = .zero };
}

fn rewriteSignatureSchemeListForTest(ext_data: []u8, schemes: []const SignatureScheme) void {
    assert(schemes.len != 0);
    var i: usize = 2;
    while (i < ext_data.len) : (i += 2) {
        const scheme = schemes[(i - 2) / 2 % schemes.len];
        memx.writeInt(u16, ext_data[i..][0..2], @backingInt(scheme));
    }
}

fn removeClientHelloExtensionForTest(
    ch: []u8,
    ext_type: extension_type.ExtensionType,
) []u8 {
    const ext_len_off = clientHelloExtensionsLenOffset(ch);
    const exts_len = memx.readInt(u16, ch[ext_len_off..][0..2]);
    var pos = ext_len_off + 2;
    const exts_end = pos + exts_len;
    const target = @backingInt(ext_type);
    while (pos + 4 <= exts_end) {
        const et = memx.readInt(u16, ch[pos..][0..2]);
        const el = memx.readInt(u16, ch[pos + 2 ..][0..2]);
        const next_pos = pos + 4 + el;
        if (et == target) {
            const removed = next_pos - pos;
            @memmove(ch[pos .. ch.len - removed], ch[next_pos..]);
            const new_len = ch.len - removed;
            memx.writeInt(u16, ch[ext_len_off..][0..2], exts_len - @as(u16, @intCast(removed)));
            const body_len: u24 = @intCast(new_len - handshake_header_len);
            ch[1] = @truncate(body_len >> 16);
            ch[2] = @truncate(body_len >> 8);
            ch[3] = @truncate(body_len);
            return ch[0..new_len];
        }
        pos = next_pos;
    }
    unreachable;
}

fn encodeClientHelloWithSignatureOffersForTest(
    out: []u8,
    client_keypair: x25519.KeyPair,
    sig_schemes: []const SignatureScheme,
    cert_sig_schemes: ?[]const SignatureScheme,
) ![]const u8 {
    const raw = try encodeClientHelloForTest(out, client_keypair.public_key, null, &.{});
    const sig_algs = @constCast(client_hello.extension(
        raw,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    rewriteSignatureSchemeListForTest(sig_algs, sig_schemes);
    if (cert_sig_schemes) |cert_schemes| {
        const sig_algs_cert = @constCast(client_hello.extension(
            raw,
            @backingInt(extension_type.ExtensionType.signature_algorithms_cert),
        ) orelse unreachable);
        rewriteSignatureSchemeListForTest(sig_algs_cert, cert_schemes);
        return raw;
    }
    return removeClientHelloExtensionForTest(out[0..raw.len], .signature_algorithms_cert);
}

fn acceptWithSignatureOffersForTest(
    server: *ServerHandshake,
    sig_schemes: []const SignatureScheme,
    cert_sig_schemes: ?[]const SignatureScheme,
    out: []u8,
) ![]const u8 {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloWithSignatureOffersForTest(
        &ch_buf,
        client_keypair,
        sig_schemes,
        cert_sig_schemes,
    );
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    return server.acceptClientHello(record[0 .. frame.header_len + ch.len], out);
}

fn leafCertificateFromFlightForTest(
    record: []const u8,
    rx: *RecordLayer,
    out: []u8,
) ![]const u8 {
    var wire_record: [4096]u8 = undefined;
    @memcpy(wire_record[0..record.len], record);
    const dec = try rx.decrypt(wire_record[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    var hr: HandshakeReader = .init(dec.content);
    while (try hr.next()) |msg| {
        if (msg.type != .certificate) continue;
        // RFC 8446 §4.4.2: header(4) + context_len(1) + context + list_len(3) + cert_len(3) + cert
        const ctx_len = msg.raw[4];
        const first_cert_off = 4 + 1 + ctx_len + 3;
        const cert_len = memx.readInt(u24, msg.raw[first_cert_off..][0..3]);
        const cert = msg.raw[first_cert_off + 3 ..][0..cert_len];
        @memcpy(out[0..cert.len], cert);
        return out[0..cert.len];
    }
    return error.MissingCertificate;
}

fn acceptWithSignatureSchemesForTest(
    server: *ServerHandshake,
    schemes: []const SignatureScheme,
    out: []u8,
) ![]const u8 {
    assert(schemes.len != 0);
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const sig_algs = @constCast(client_hello.extension(
        ch,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    var i: usize = 2;
    while (i < sig_algs.len) : (i += 2) {
        const scheme = schemes[(i - 2) / 2 % schemes.len];
        memx.writeInt(u16, sig_algs[i..][0..2], @backingInt(scheme));
    }
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    return server.acceptClientHello(record[0 .. frame.header_len + ch.len], out);
}

fn certificateVerifySchemeForTest(record: []const u8, rx: *RecordLayer) !SignatureScheme {
    var wire_record: [4096]u8 = undefined;
    @memcpy(wire_record[0..record.len], record);
    const dec = try rx.decrypt(wire_record[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    var hr: HandshakeReader = .init(dec.content);
    while (try hr.next()) |msg| {
        if (msg.type != .certificate_verify) continue;
        return @fromBackingInt(memx.readInt(u16, msg.raw[4..6]));
    }
    return error.MissingCertificateVerify;
}

fn clientHelloCipherSuites(client_hello_msg: []u8) []u8 {
    const suites_len_offset = handshake_header_len + 2 + 32 + 1;
    const suites_len = memx.readInt(u16, client_hello_msg[suites_len_offset..][0..2]);
    return client_hello_msg[suites_len_offset + 2 ..][0..suites_len];
}

fn patchClientHelloCipherSuites(client_hello_msg: []u8, recognized: ?CipherSuite) void {
    const suites = clientHelloCipherSuites(client_hello_msg);
    for (0..suites.len / 2) |i| {
        memx.writeInt(u16, suites[i * 2 ..][0..2], @intCast(0x1234 + i));
    }
    if (recognized) |suite| {
        const entry = suites.len / 4;
        memx.writeInt(u16, suites[entry * 2 ..][0..2], @backingInt(suite));
    }
}

// RFC 8446 §6 — alerts before handshake protection are plaintext records.
test "sendAlert: plaintext fatal alert before ClientHello" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [16]u8 = undefined;
    const rec = try hs.sendAlert(.decode_error, &out);
    try testing.expectEqualSlices(u8, &.{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x32 }, rec);
    try testing.expectError(error.PendingWrite, hs.sendAlert(.decode_error, &out));
}

// RFC 8446 §6.1 — close_notify is sent as a warning-level alert.
test "sendAlert: encrypted close_notify after handshake" {
    var server = try connectedTestServer();
    defer server.deinit();
    var peer = try server.tx.clone();
    defer peer.deinit();
    var out: [64]u8 = undefined;
    const rec = try server.sendAlert(.close_notify, &out);

    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(.alert, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x00 }, dec.content);
}

// RFC 8446 §D.4 — CCS before ClientHello is outside the compatibility window.
test "handleRecord: rejects ChangeCipherSpec before ClientHello" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §D.4 — a compatibility CCS with exactly payload 0x01 is ignored
// after ClientHello and before the peer Finished.
test "handleRecord: drops valid ChangeCipherSpec while waiting for client Finished" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    _ = try hs.handleRecord(record[0 .. frame.header_len + ch.len], &out);
    hs.completeWrite();

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectEqual(Event.none, try hs.handleRecord(&ccs, &out));
}

// RFC 8446 §D.4 — any CCS payload other than exactly byte 0x01 is invalid.
test "handleRecord: rejects malformed ChangeCipherSpec payload" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    _ = try hs.handleRecord(record[0 .. frame.header_len + ch.len], &out);
    hs.completeWrite();

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x02 };
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §5 — server handleRecord emits ServerHello and blocks until written.
test "handleRecord: ClientHello returns ServerHello write and enforces pending write" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    const ev = try hs.handleRecord(record[0 .. frame.header_len + ch.len], &out);
    try testing.expectEqual(.wait_client_finished, hs.state);
    const written = ev.write;
    const hdr = try frame.parseHeader(written);
    try testing.expectEqual(.handshake, hdr.content_type);
    try testing.expectError(
        error.PendingWrite,
        hs.handleRecord(record[0 .. frame.header_len + ch.len], &out),
    );
    hs.completeWrite();
}

// RFC 8446 §5.1 — handshake records cannot carry zero-length fragments.
test "handleRecord: zero-length plaintext handshake is rejected" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var rec = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x00 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&rec, &out));
}

// RFC 8446 §5.1 — application_data is invalid before the handshake completes.
test "handleRecord: rejects application_data before connected" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var rec = [_]u8{ 0x17, 0x03, 0x03, 0x00, 0x05 } ++ @as([5]u8, @splat(0));
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&rec, &out));
}

test "acceptClientHello: emits ServerHello and installs handshake keys" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{ "h2", "http/1.1" },
    );
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer hs.deinit();
    hs.supportAlpn(&.{"http/1.1"});
    var out: [256]u8 = undefined;
    const sh_record = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    try testing.expectEqual(.wait_client_finished, hs.state);
    try testing.expectEqualStrings("http/1.1", hs.selectedAlpnProtocol().?);

    const hdr = try frame.parseHeader(sh_record);
    try testing.expectEqual(.handshake, hdr.content_type);
    try testing.expectEqual(frame.header_len + @as(usize, hdr.length()), sh_record.len);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqual(.aes_128_gcm_sha256, sh.cipher_suite);
    // The echo comes from the keypair the server actually used, which for the
    // P-256 case is generated inside the config.
    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    if (offers_x25519) {
        try testing.expectEqualSlices(
            u8,
            &hs.keypairs.x25519.public_key.data,
            parsedShareBytes(sh),
        );
    } else {
        // The server derives its P-256 key lazily, so its public key is not
        // materialized here; check the echo's shape, and the client below
        // verifies the exchange end to end.
        try testing.expectEqual(p256.public_length, parsedShareBytes(sh).len);
        try testing.expectEqual(@as(u8, 0x04), parsedShareBytes(sh)[0]);
    }

    var client_hs: ClientHandshake = .init(.{
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client_hs.deinit();
    client_hs.injectClientHello(ch);
    try client_hs.processServerHello(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqualSlices(u8, &client_hs.rx.iv.data, &hs.tx.iv.data);
    try testing.expectEqualSlices(u8, &client_hs.tx.iv.data, &hs.rx.iv.data);
}

// RFC 8446 Appendix D.4 — if the client sends a non-empty legacy_session_id,
// the server sends a compatibility ChangeCipherSpec after ServerHello and
// before the encrypted handshake flight.
// RFC 8446 §4.1.4 — when ClientHello offers X25519 in supported_groups but no
// X25519 KeyShareEntry, the server sends HRR requesting X25519.
// RFC 8446 §4.2.7, §4.2.8 — a server that supports secp256r1 may select a
// P-256 key share when the client offers only that implemented group.
test "acceptClientHello: negotiates secp256r1 key share" {
    const client_x25519: x25519.KeyPair = .generate();
    const server_x25519: x25519.KeyPair = .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const server_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_b));

    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_x25519.public_key, null, &.{});
    var p256_ch_buf: [768]u8 = undefined;
    const p256_ch = clientHelloWithP256KeyShare(&p256_ch_buf, ch, client_p256.public_key);
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(p256_ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..p256_ch.len], p256_ch);

    var hs: ServerHandshake = .init(
        .{},
        .{
            .keypairs = .initWithP256(server_x25519, server_p256),
            .random = .zero,
        },
    );
    defer hs.deinit();
    var out: [512]u8 = undefined;
    const sh_record = try hs.acceptClientHello(
        record[0 .. frame.header_len + p256_ch.len],
        &out,
    );

    const hdr = try frame.parseHeader(sh_record);
    const sh = sh_record[frame.header_len..][0..hdr.length()];
    var found_p256_key_share = false;
    var i: usize = 0;
    while (i + 4 < sh.len) : (i += 1) {
        if (sh[i] == 0x00 and sh[i + 1] == 0x33) {
            try testing.expectEqualSlices(
                u8,
                &.{ 0x00, 0x45, 0x00, 0x17, 0x00, 0x41 },
                sh[i + 2 ..][0..6],
            );
            try testing.expectEqualSlices(
                u8,
                &server_p256.public_key.data,
                sh[i + 8 ..][0..p256.public_length],
            );
            found_p256_key_share = true;
            break;
        }
    }
    try testing.expect(found_p256_key_share);
    try testing.expectEqual(NamedGroup.secp256r1, hs.negotiated_group);
    try testing.expectEqual(.wait_client_finished, hs.state);
}

const ClientShareForTest = enum { x25519, secp256r1 };

// RFC 7748 §6.1 — Alice's scalar and public key: a deferred X25519 key must
// derive to exactly this.
const test_x25519_seed = stdx.fmt.comptimeHex("77076d0a7318a57d3c16c17251b26645" ++
    "df4c2f87ebc0992ab177fba51db92c2a");
const test_x25519_public = stdx.fmt.comptimeHex("8520f0098930a754748b7ddcb43ef75a" ++
    "0dbf3a0d26381af4eba4a98eaa9b4e6a");

fn deferredServerHello(
    hs: *ServerHandshake,
    server_p256_secret: p256.SecretKey,
    client_share: ClientShareForTest,
    out: []u8,
) !server_hello.ServerHello {
    const client_x25519: x25519.KeyPair = .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [512]u8 = undefined;
    const x25519_ch = try encodeClientHelloForTest(&ch_buf, client_x25519.public_key, null, &.{});
    var p256_ch_buf: [768]u8 = undefined;
    const ch = switch (client_share) {
        .x25519 => x25519_ch,
        .secp256r1 => clientHelloWithP256KeyShare(&p256_ch_buf, x25519_ch, client_p256.public_key),
    };
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    hs.* = .init(
        .{},
        .{
            .keypairs = .initDeferred(.init(test_x25519_seed), server_p256_secret),
            .random = .zero,
        },
    );
    const sh_record = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], out);
    const hdr = try frame.parseHeader(sh_record);
    return server_hello.parse(sh_record[frame.header_len..][0..hdr.length()]);
}

// RFC 8446 §4.2.8, RFC 7748 §6.1 — selecting X25519 derives the deferred
// X25519 key, never the unused P-256 one, and the ServerHello share is the
// scalar's public key.
test "acceptClientHello: X25519 selection derives only the deferred X25519 key" {
    try skipOutsideDefaultFirstFlight();
    var hs: ServerHandshake = undefined;
    var out: [512]u8 = undefined;
    const sh = try deferredServerHello(&hs, .init(test_p256_seed_b), .x25519, &out);
    defer hs.deinit();
    try testing.expectEqual(NamedGroup.x25519, hs.negotiated_group);
    try testing.expect(hs.keypairs.derived.eql(.init(.{ .x25519 = true })));
    try testing.expectEqualSlices(u8, &test_x25519_public, &sh.key_share.x25519.data);
}

// RFC 8446 §4.2.8.2 — selecting secp256r1 derives the deferred P-256 key,
// never the unused X25519 one, and the ServerHello share is the scalar's
// SEC1 point.
test "acceptClientHello: P-256 selection never derives the deferred X25519 key" {
    const expected = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_b));
    var hs: ServerHandshake = undefined;
    var out: [512]u8 = undefined;
    const sh = try deferredServerHello(&hs, .init(test_p256_seed_b), .secp256r1, &out);
    defer hs.deinit();
    try testing.expectEqual(NamedGroup.secp256r1, hs.negotiated_group);
    try testing.expect(hs.keypairs.derived.eql(.init(.{ .p256 = true })));
    try testing.expect(mem.allEqual(u8, &hs.keypairs.x25519.public_key.data, 0));
    try testing.expectEqualSlices(u8, &expected.public_key.data, &sh.key_share.secp256r1.data);
    try testing.expectEqual(.wait_client_finished, hs.state);
}

// SEC 1 §3.2.1 — an invalid deferred scalar is redrawn at selection time. The
// handshake proceeds on a consistent keypair instead of failing.
test "acceptClientHello: an invalid deferred P-256 scalar is redrawn" {
    var hs: ServerHandshake = undefined;
    var out: [512]u8 = undefined;
    const sh = try deferredServerHello(&hs, .init(@splat(0)), .secp256r1, &out);
    defer hs.deinit();
    try testing.expectEqual(NamedGroup.secp256r1, hs.negotiated_group);
    const check = try p256.KeyPair.fromSecret(hs.keypairs.p256.secret_key);
    try testing.expectEqualSlices(u8, &check.public_key.data, &sh.key_share.secp256r1.data);
}

// RFC 8446 §4.2.8.2, §7.1 — client and server derive matching handshake keys
// when the only offered key share is secp384r1.
test "acceptClientHello: negotiates secp384r1 key share" {
    const client_x25519: x25519.KeyPair = .generate();
    const server_x25519: x25519.KeyPair = .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const server_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_b));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    const server_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_b));

    var p384_ch_buf: [768]u8 = undefined;
    const p384_ch = (try client_hello.encodeRetry(&p384_ch_buf, .{
        .random = .zero,
        .x25519_public_key = client_x25519.public_key,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = .secp384r1,
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(p384_ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..p384_ch.len], p384_ch);

    var hs: ServerHandshake = .init(
        .{},
        .{
            .keypairs = .initWithP256P384(server_x25519, server_p256, server_p384),
            .random = .zero,
        },
    );
    defer hs.deinit();
    var out: [512]u8 = undefined;
    const sh_record = try hs.acceptClientHello(
        record[0 .. frame.header_len + p384_ch.len],
        &out,
    );
    try testing.expectEqual(NamedGroup.secp384r1, hs.negotiated_group);

    const hdr = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqualSlices(u8, &server_p384.public_key.data, &sh.key_share.secp384r1.data);

    var client_hs: ClientHandshake = .init(.{
        .keypairs = .initWithP256P384(client_x25519, client_p256, client_p384),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client_hs.deinit();
    client_hs.injectClientHello(p384_ch);
    try client_hs.processServerHello(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqualSlices(u8, &client_hs.rx.iv.data, &hs.tx.iv.data);
    try testing.expectEqualSlices(u8, &client_hs.tx.iv.data, &hs.rx.iv.data);
}

// RFC 8446 §4.1.4 — if the server selects P-256 and the ClientHello omitted a
// matching share, the retry request names secp256r1.
test "acceptClientHello: emits HelloRetryRequest for missing secp256r1 key share" {
    const client_x25519: x25519.KeyPair = .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_x25519.public_key, null, &.{});
    var p256_ch_buf: [768]u8 = undefined;
    const p256_ch = clientHelloWithP256KeyShare(&p256_ch_buf, ch, client_p256.public_key);
    patchClientHelloKeyShareGroup(p256_ch_buf[0..p256_ch.len], 0x6a6a);

    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(p256_ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..p256_ch.len], p256_ch);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var out: [256]u8 = undefined;
    const hrr_record = try server.acceptClientHello(
        record[0 .. frame.header_len + p256_ch.len],
        &out,
    );
    const hrr_hdr = try frame.parseHeader(hrr_record);
    const hrr = try server_hello.parseHelloRetryRequest(
        hrr_record[frame.header_len..][0..hrr_hdr.length()],
    );
    try testing.expectEqual(NamedGroup.secp256r1, hrr.selected_group.?);
}

// RFC 8446 §4.1.2 — after HelloRetryRequest, ClientHello2 may differ from
// ClientHello1 only in the explicitly permitted fields. SNI and ALPN are not
// among them, so either change is rejected with illegal_parameter.
test "acceptClientHello: rejects ClientHello2 with changed SNI or ALPN after HRR" {
    const Case = struct {
        ch1_sni: []const u8,
        ch2_sni: []const u8,
        ch1_alpn: root.AlpnProtocols,
        ch2_alpn: root.AlpnProtocols,
    };
    const cases = [_]Case{
        .{
            .ch1_sni = "one.example",
            .ch2_sni = "two.example",
            .ch1_alpn = &.{"h2"},
            .ch2_alpn = &.{"h2"},
        },
        .{
            .ch1_sni = "one.example",
            .ch2_sni = "one.example",
            .ch1_alpn = &.{"h2"},
            .ch2_alpn = &.{"http/1.1"},
        },
    };

    for (cases) |case| {
        const client_keypair: x25519.KeyPair = .generate();
        var ch1_buf: [512]u8 = undefined;
        const ch1 = try encodeClientHelloForTest(
            &ch1_buf,
            client_keypair.public_key,
            case.ch1_sni,
            case.ch1_alpn,
        );
        patchClientHelloKeyShareGroup(@constCast(ch1), 0x6a6a);

        var ch1_record: [1024]u8 = undefined;
        const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
        ch1_header.write(ch1_record[0..frame.header_len]);
        @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);

        var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
        defer server.deinit();
        server.supportAlpn(&.{ "h2", "http/1.1" });
        var out: [512]u8 = undefined;
        _ = try server.acceptClientHello(ch1_record[0 .. frame.header_len + ch1.len], &out);
        try testing.expectEqualStrings("one.example", server.clientServerName().?);
        try testing.expectEqualStrings("h2", server.selectedAlpnProtocol().?);

        var ch2_buf: [512]u8 = undefined;
        const ch2 = try encodeClientHelloForTest(
            &ch2_buf,
            client_keypair.public_key,
            case.ch2_sni,
            case.ch2_alpn,
        );
        var ch2_record: [1024]u8 = undefined;
        const ch2_header: frame.Header = .init(.handshake, @intCast(ch2.len));
        ch2_header.write(ch2_record[0..frame.header_len]);
        @memcpy(ch2_record[frame.header_len..][0..ch2.len], ch2);

        try testing.expectError(
            error.IllegalParameter,
            server.acceptClientHello(ch2_record[0 .. frame.header_len + ch2.len], &out),
        );
        // Transactional reset (#160): the rejected ClientHello2 clears the
        // negotiation state ClientHello1 installed; a retry negotiates
        // purely from its own contents.
        try testing.expect(server.clientServerName() == null);
        try testing.expect(server.selectedAlpnProtocol() == null);
    }
}

// RFC 8446 §4.1.2, §4.2.10 — ClientHello2 MUST remove early_data because
// 0-RTT is not compatible with HelloRetryRequest.
test "acceptClientHello: rejects early_data in ClientHello2 after HRR" {
    const psk: [32]u8 = @splat(0x5a);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82 };
    const Lookup = struct {
        fn lookup(_: *anyopaque, offered_identity: []const u8) ?PskEntry {
            if (!mem.eql(u8, offered_identity, &identity)) return null;
            return .{
                .psk = &psk,
                .cipher_suite = .aes_128_gcm_sha256,
                .max_early_data_size = 16384,
                .alpn = null,
            };
        }
    };

    const client_keypair: x25519.KeyPair = .generate();
    var ch1_buf: [512]u8 = undefined;
    const ch1 = try encodeClientHelloForTest(&ch1_buf, client_keypair.public_key, null, &.{});
    patchClientHelloKeyShareGroup(ch1, 0x6a6a);
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);

    var lookup_context: u8 = 0;
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var out: [1024]u8 = undefined;
    _ = try server.acceptClientHello(ch1_record[0 .. frame.header_len + ch1.len], &out);
    try testing.expect(server.early_rx == null);

    var ch2_buf: [1024]u8 = undefined;
    const ch2_result = try encodeClientHelloWithPskForTest(
        &ch2_buf,
        client_keypair.public_key,
        null,
        &.{},
        .psk_dhe_ke,
        &identity,
        0,
        Sha256.digest_length,
        true,
    );
    const early = hkdf.HkdfSha256.pskEarlySecret(&psk);
    const binder_key = hkdf.HkdfSha256.resumptionBinderKey(early);
    const finished_key = hkdf.HkdfSha256.finishedKey(binder_key);
    var transcript_hash: hkdf.HkdfSha256.TranscriptHash = undefined;
    Sha256.hash(ch2_result.msg[0..ch2_result.prefix_len], &transcript_hash.data, .{});
    const binder = hkdf.HkdfSha256.binder(finished_key, &transcript_hash);
    @memcpy(ch2_result.msg[ch2_result.binder_offset..][0..binder.len], &binder);

    var ch2_record: [1536]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(ch2_result.msg.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..ch2_result.msg.len], ch2_result.msg);
    const ch2_record_slice = ch2_record[0 .. frame.header_len + ch2_result.msg.len];
    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(ch2_record_slice, &out),
    );
    try testing.expect(server.early_rx == null);
}

/// Test-only fixed-buffer harness for the RFC 8446 §4.1.2 PSK identity
/// continuity tests. Owns the ClientHello1 and HelloRetryRequest bytes so
/// ClientHello2 binders can be computed over the exact retry transcript
/// (§4.2.11.2: message_hash(ClientHello1) || HRR || Truncate(ClientHello2)).
const RetryPskHarness = struct {
    base: [4096]u8 = undefined,
    ch2_base: [4096]u8 = undefined,
    ch1_msg: [4096]u8 = undefined,
    ch2_msg: [4096]u8 = undefined,
    ch1_record: [4096]u8 = undefined,
    ch2_record: [4096]u8 = undefined,
    hrr_record: [512]u8 = undefined,
    out: [1024]u8 = undefined,
    ch1_len: usize = 0,
    hrr_len: usize = 0,

    fn encodeBase(buf: []u8, keypair: x25519.KeyPair) !client_hello.PskEncodeResult {
        // Identity "x" is a placeholder: clientHelloWithPskIdentities
        // replaces the whole pre_shared_key extension.
        return encodeClientHelloWithPskForTest(
            buf,
            keypair.public_key,
            null,
            &.{},
            .psk_dhe_ke,
            "x",
            0,
            Sha256.digest_length,
            false,
        );
    }

    /// Build a framed ClientHello1 whose pre_shared_key extension carries
    /// `offers` (plus `identities_slack` trailing bytes inside the identities
    /// vector, for malformed-input regressions) and whose key_share group is
    /// patched to `share_group` (0x6a6a GREASE forces HelloRetryRequest; the
    /// real group leaves a usable share). Retains the message for
    /// `ch1Msg()`.
    fn buildCh1Record(
        self: *RetryPskHarness,
        keypair: x25519.KeyPair,
        offers: []const TestPskOffer,
        identities_slack: usize,
        share_group: u16,
    ) ![]u8 {
        const base = try encodeBase(&self.base, keypair);
        const multi = try clientHelloWithPskIdentities(
            &self.ch1_msg,
            base.msg,
            offers,
            identities_slack,
        );
        patchClientHelloKeyShareGroup(self.ch1_msg[0..multi.msg.len], share_group);
        self.ch1_len = multi.msg.len;
        return handshakeRecord(&self.ch1_record, self.ch1_msg[0..self.ch1_len]);
    }

    /// Feed `server` a ClientHello1 with no usable key_share (GREASE group,
    /// so the server must HelloRetryRequest) and `offers` as its
    /// pre_shared_key identity list. Binders stay zero-filled: after an HRR
    /// the binder must be recomputed anyway (§4.1.2), so CH1 binder validity
    /// is irrelevant on this path.
    fn sendCh1(
        self: *RetryPskHarness,
        server: *ServerHandshake,
        keypair: x25519.KeyPair,
        offers: []const TestPskOffer,
    ) !void {
        const record = try self.buildCh1Record(keypair, offers, 0, 0x6a6a);
        const hrr = try server.acceptClientHello(record, &self.out);
        try testing.expectEqual(.wait_ch, server.state);
        const hrr_hdr = try frame.parseHeader(hrr);
        try testing.expectEqual(.handshake, hrr_hdr.content_type);
        self.hrr_len = hrr.len;
        @memcpy(self.hrr_record[0..hrr.len], hrr);
    }

    /// Build an unframed ClientHello2 with the same non-PSK fields as the
    /// harness ClientHello1, `offers` as its pre_shared_key identity list,
    /// and optionally `identities_slack` trailing bytes inside the
    /// identities vector (malformed-input regressions).
    fn buildCh2(
        self: *RetryPskHarness,
        keypair: x25519.KeyPair,
        offers: []const TestPskOffer,
        identities_slack: usize,
    ) !MultiPskClientHello {
        const base = try encodeBase(&self.ch2_base, keypair);
        const multi = try clientHelloWithPskIdentities(
            &self.ch2_msg,
            base.msg,
            offers,
            identities_slack,
        );
        return multi;
    }

    fn frameCh2(self: *RetryPskHarness, msg: []const u8) []u8 {
        return handshakeRecord(&self.ch2_record, msg);
    }

    fn ch1Msg(self: *const RetryPskHarness) []const u8 {
        return self.ch1_msg[0..self.ch1_len];
    }

    /// The HelloRetryRequest handshake message (record header stripped).
    fn hrrMsg(self: *const RetryPskHarness) []const u8 {
        return self.hrr_record[frame.header_len..self.hrr_len];
    }
};

fn handshakeRecord(out: []u8, msg: []const u8) []u8 {
    const header: frame.Header = .init(.handshake, @intCast(msg.len));
    header.write(out[0..frame.header_len]);
    @memcpy(out[frame.header_len..][0..msg.len], msg);
    return out[0 .. frame.header_len + msg.len];
}

const TestPskOffer = struct {
    identity: []const u8,
    obfuscated_ticket_age: u32 = 0,
    /// Binder entry length emitted for this offer. RFC 8446 §4.2.11.2: the
    /// binder is an HMAC over the transcript hash, so its length is the hash
    /// output of the PSK's cipher suite (32 SHA-256, 48 SHA-384).
    binder_len: u8 = Sha256.digest_length,
};

const MultiPskClientHello = struct {
    msg: []u8,
    /// Offset where the binders list begins: the binder transcript prefix
    /// is msg[0..binder_list_offset]. RFC 8446 §4.2.11.2.
    binder_list_offset: usize,
};

/// Test-only ClientHello builder for pre_shared_key offers carrying an
/// arbitrary identity list (the production encoder offers one identity).
/// Replaces the trailing pre_shared_key extension of a single-identity
/// `encodeWithPsk` message and patches the enclosing length fields
/// (handshake header u24, extensions block u16, ext_data u16). RFC 8446
/// §4.2.11: pre_shared_key is the last extension, so nothing after it moves.
/// Binders are emitted zero-filled with each offer's `binder_len`; the
/// caller patches them via `multiPskBinderOffset`. `identities_slack` appends
/// trailing bytes inside the identities vector (counted in its length, not
/// part of any entry) for malformed-input regressions.
fn clientHelloWithPskIdentities(
    out: []u8,
    base: []const u8,
    offers: []const TestPskOffer,
    identities_slack: usize,
) (error{ BufferTooShort, NoPskExtension } || client_hello.ParseError)!MultiPskClientHello {
    const parsed = try client_hello.parse(base, .{});
    const psk_ext = parsed.psk_ext orelse return error.NoPskExtension;
    // psk_ext points at ext_data; the 4-byte extension header precedes it.
    const ext_start = (@intFromPtr(psk_ext.ptr) - @intFromPtr(base.ptr)) - 4;

    var identities_len: usize = identities_slack;
    var binders_len: usize = 2;
    for (offers) |offer| {
        identities_len += 2 + offer.identity.len + 4;
        binders_len += 1 + offer.binder_len;
    }
    const ext_data_len: usize = 2 + identities_len + binders_len;
    const total: usize = ext_start + 4 + ext_data_len;
    if (out.len < total) return error.BufferTooShort;

    @memcpy(out[0..ext_start], base[0..ext_start]);
    var w: wiremod.Writer = .init(out[ext_start..]);
    w.appendAssumeCapacity(u16, 0x0029); // ExtensionType.pre_shared_key
    w.appendAssumeCapacity(u16, @intCast(ext_data_len));
    w.appendAssumeCapacity(u16, @intCast(identities_len));
    for (offers) |offer| {
        w.appendAssumeCapacity(u16, @intCast(offer.identity.len));
        w.appendSliceAssumeCapacity(offer.identity);
        w.appendAssumeCapacity(u32, offer.obfuscated_ticket_age);
    }
    const slack: [8]u8 = @splat(0);
    var slack_left = identities_slack;
    while (slack_left >= slack.len) : (slack_left -= slack.len) w.appendSliceAssumeCapacity(&slack);
    if (slack_left > 0) w.appendSliceAssumeCapacity(slack[0..slack_left]);
    const binder_list_offset = ext_start + w.end;
    w.appendAssumeCapacity(u16, @intCast(binders_len - 2));
    for (offers) |offer| {
        w.appendAssumeCapacity(u8, offer.binder_len);
        var binder: [48]u8 = @splat(0); // max binder length covers SHA-384
        w.appendSliceAssumeCapacity(binder[0..offer.binder_len]);
    }
    assert(w.end + ext_start == total);

    // Patch the enclosing lengths: pre_shared_key is the last extension.
    memx.writeInt(u24, out[1..4], @intCast(total - handshake_header_len));
    const ext_len_offset = clientHelloExtensionsLenOffset(out[0..total]);
    const ext_block_len = ext_start - (ext_len_offset + 2) + 4 + ext_data_len;
    memx.writeInt(u16, out[ext_len_offset..][0..2], @intCast(ext_block_len));
    return .{ .msg = out[0..total], .binder_list_offset = binder_list_offset };
}

/// Offset of offer `index`'s binder bytes in a MultiPskClientHello: the
/// binders list is a 2-byte list length, then per binder a 1-byte entry
/// length followed by the binder. RFC 8446 §4.2.11.
fn multiPskBinderOffset(
    hello: MultiPskClientHello,
    offers: []const TestPskOffer,
    index: usize,
) usize {
    var offset = hello.binder_list_offset + 2 + 1;
    for (offers[0..index]) |offer| offset += 1 + offer.binder_len;
    return offset;
}

/// SHA-256 PSK binder over the retry transcript: message_hash(ClientHello1)
/// || HelloRetryRequest || Truncate(ClientHello2). RFC 8446 §4.2.11.2,
/// §4.4.1. Mirrors verifyBinderSha's psk_dhe_ke/SHA-256 path.
fn retryTestBinderSha256(
    psk: []const u8,
    ch1_msg: []const u8,
    hrr_msg: []const u8,
    ch2_prefix: []const u8,
) [hkdf.HkdfSha256.prk_len]u8 {
    var ch1_hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(ch1_msg, &ch1_hash, .{});
    const synthetic = transcript_util.messageHashSynthetic(Sha256.digest_length, ch1_hash);
    var transcript: Sha256 = .init(.{});
    transcript.update(&synthetic);
    transcript.update(hrr_msg);
    transcript.update(ch2_prefix);
    const digest = transcript.peek();
    var th: hkdf.HkdfSha256.TranscriptHash = undefined;
    @memcpy(&th.data, &digest);
    const early = hkdf.HkdfSha256.pskEarlySecret(psk);
    const binder_key = hkdf.HkdfSha256.resumptionBinderKey(early);
    const fin_key = hkdf.HkdfSha256.finishedKey(binder_key);
    return hkdf.HkdfSha256.binder(fin_key, &th);
}

const RetryPskLookupEntry = struct {
    identity: []const u8,
    psk: []const u8,
    cipher_suite: CipherSuite,
};

const RetryPskTable = struct {
    entries: []const RetryPskLookupEntry,

    fn lookup(context: *anyopaque, identity: []const u8) ?PskEntry {
        const self: *RetryPskTable = @ptrCast(@alignCast(context));
        for (self.entries) |entry| {
            if (mem.eql(u8, entry.identity, identity))
                return PskEntry.init(entry.psk, entry.cipher_suite);
        }
        return null;
    }
};

// RFC 8446 §4.1.2 — after HelloRetryRequest, ClientHello2 may update PSK
// ages and binders and drop hash-incompatible identities, but MUST NOT
// replace an offered identity. The replacement identity here is known to
// the server and its binder is valid over the retry transcript, so without
// identity-continuity enforcement the server would accept and resume with
// the substituted PSK. Regression for #103.
test "acceptClientHello: rejects replaced PSK identity in ClientHello2 despite valid binder" {
    const psk_a: [32]u8 = @splat(0xa5);
    const psk_b: [32]u8 = @splat(0x5a);
    const identity_a = [_]u8{0x11};
    const identity_b = [_]u8{0x22};
    var table: RetryPskTable = .{ .entries = &.{
        .{
            .identity = &identity_a,
            .psk = &psk_a,
            .cipher_suite = .aes_128_gcm_sha256,
        },
        .{
            .identity = &identity_b,
            .psk = &psk_b,
            .cipher_suite = .aes_128_gcm_sha256,
        },
    } };
    const client_keypair: x25519.KeyPair = .generate();

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supportSuites(&.{.aes_128_gcm_sha256});

    var harness: RetryPskHarness = .{};
    try harness.sendCh1(&server, client_keypair, &.{.{ .identity = &identity_a }});

    // ClientHello2 substitutes identity_b for identity_a, with a binder
    // psk_b computes correctly over the retry transcript.
    const offers = [_]TestPskOffer{.{ .identity = &identity_b }};
    const ch2 = try harness.buildCh2(client_keypair, &offers, 0);
    const binder = retryTestBinderSha256(
        &psk_b,
        harness.ch1Msg(),
        harness.hrrMsg(),
        ch2.msg[0..ch2.binder_list_offset],
    );
    @memcpy(harness.ch2_msg[multiPskBinderOffset(ch2, &offers, 0)..][0..binder.len], &binder);

    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out),
    );
    try testing.expectEqual(.wait_ch, server.state);
    try testing.expect(server.selected_psk == null);
}

// RFC 8446 §4.1.2 — ClientHello2's pre_shared_key identity list must be
// ClientHello1's in offer order: identities may not be added, reordered, or
// (for identities the server knows are hash-compatible with the HRR cipher
// suite) dropped. Binders are zero: the continuity check runs before binder
// verification, so these rejections are its own.
test "acceptClientHello: rejects added, reordered, or dropped PSK identities in CH2" {
    const psk_a: [32]u8 = @splat(0xa5);
    const psk_b: [32]u8 = @splat(0x5a);
    const identity_a = [_]u8{0x11};
    const identity_b = [_]u8{0x22};
    var table: RetryPskTable = .{ .entries = &.{
        .{
            .identity = &identity_a,
            .psk = &psk_a,
            .cipher_suite = .aes_128_gcm_sha256,
        },
        .{
            .identity = &identity_b,
            .psk = &psk_b,
            .cipher_suite = .aes_128_gcm_sha256,
        },
    } };
    const client_keypair: x25519.KeyPair = .generate();

    const Case = struct {
        ch1: []const TestPskOffer,
        ch2: []const TestPskOffer,
    };
    const cases = [_]Case{
        // Addition: identity_b was never offered in ClientHello1.
        .{ .ch1 = &.{.{ .identity = &identity_a }}, .ch2 = &.{
            .{ .identity = &identity_a },
            .{ .identity = &identity_b },
        } },
        // Reorder: both identities retained, but out of offer order.
        .{ .ch1 = &.{
            .{ .identity = &identity_a },
            .{ .identity = &identity_b },
        }, .ch2 = &.{
            .{ .identity = &identity_b },
            .{ .identity = &identity_a },
        } },
        // Removal of a known hash-compatible identity: only incompatible
        // (or unresolvable) identities may be dropped.
        .{ .ch1 = &.{
            .{ .identity = &identity_a },
            .{ .identity = &identity_b },
        }, .ch2 = &.{.{ .identity = &identity_b }} },
    };

    for (cases) |case| {
        var server: ServerHandshake = .init(
            .{
                .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
            },
            .{
                .keypairs = try .init(.generate()),
                .random = .zero,
            },
        );
        defer server.deinit();
        server.supportSuites(&.{.aes_128_gcm_sha256});

        var harness: RetryPskHarness = .{};
        try harness.sendCh1(&server, client_keypair, case.ch1);
        const ch2 = try harness.buildCh2(client_keypair, case.ch2, 0);
        try testing.expectError(
            error.IllegalParameter,
            server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out),
        );
    }
}

// RFC 8446 §4.1.2 — the permitted ClientHello2 pre_shared_key updates: the
// client may recompute obfuscated_ticket_age and binders, and may drop
// identities hash-incompatible with the HRR cipher suite — established by
// the lookup entry for known PSKs or by the binder length (§4.2.11.2: the
// binder length is the PSK's hash output) for unknown ones. Each case must
// still resume with the retained PSK.
test "acceptClientHello: accepts permitted ClientHello2 PSK updates after HRR" {
    const psk_compatible: [32]u8 = @splat(0x33);
    const psk_incompatible: [48]u8 = @splat(0x66);
    const identity_compatible = [_]u8{0x33};
    const identity_incompatible = [_]u8{0x66};
    const identity_unknown = [_]u8{0x99};
    var table: RetryPskTable = .{ .entries = &.{
        .{
            .identity = &identity_compatible,
            .psk = &psk_compatible,
            .cipher_suite = .aes_128_gcm_sha256,
        },
        .{
            .identity = &identity_incompatible,
            .psk = &psk_incompatible,
            .cipher_suite = .aes_256_gcm_sha384,
        },
    } };
    const client_keypair: x25519.KeyPair = .generate();

    const Case = struct {
        ch1: []const TestPskOffer,
        ch2: []const TestPskOffer,
    };
    const cases = [_]Case{
        // Age/binder recomputation only: same identity, new age, binder
        // recomputed over the retry transcript.
        .{ .ch1 = &.{.{ .identity = &identity_compatible }}, .ch2 = &.{
            .{ .identity = &identity_compatible, .obfuscated_ticket_age = 0x11223344 },
        } },
        // Permitted removal: identity_incompatible resolves to a SHA-384
        // PSK (48-byte binder), incompatible with the HRR's AES-128/SHA-256
        // suite — the one removal §4.1.2 permits.
        .{ .ch1 = &.{
            .{ .identity = &identity_incompatible, .binder_len = 48 },
            .{ .identity = &identity_compatible },
        }, .ch2 = &.{.{ .identity = &identity_compatible }} },
        // Permitted removal: identity_unknown does not resolve in the
        // lookup, and its 48-byte binder (§4.2.11.2: binder length = the
        // PSK's hash output) claims a SHA-384 PSK — incompatible with the
        // HRR suite, so it may be dropped.
        .{ .ch1 = &.{
            .{ .identity = &identity_unknown, .binder_len = 48 },
            .{ .identity = &identity_compatible },
        }, .ch2 = &.{.{ .identity = &identity_compatible }} },
    };

    for (cases) |case| {
        var server: ServerHandshake = .init(
            .{
                .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
            },
            .{
                .keypairs = try .init(.generate()),
                .random = .zero,
            },
        );
        defer server.deinit();
        server.supportSuites(&.{.aes_128_gcm_sha256});

        var harness: RetryPskHarness = .{};
        try harness.sendCh1(&server, client_keypair, case.ch1);
        const ch2 = try harness.buildCh2(client_keypair, case.ch2, 0);
        const binder = retryTestBinderSha256(
            &psk_compatible,
            harness.ch1Msg(),
            harness.hrrMsg(),
            ch2.msg[0..ch2.binder_list_offset],
        );
        @memcpy(harness.ch2_msg[multiPskBinderOffset(ch2, case.ch2, 0)..][0..binder.len], &binder);

        _ = try server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out);
        try testing.expectEqual(.wait_client_finished, server.state);
        try testing.expect(server.selected_psk != null);
        // The retained identity is index 0 in ClientHello2's offer list.
        try testing.expectEqual(@as(u16, 0), server.selected_psk_index);
        try testing.expectEqualSlices(u8, &psk_compatible, server.selected_psk.?.psk);
    }
}

// RFC 8446 §4.1.2 — identity continuity across a HelloRetryRequest requires
// retaining ClientHello1's offered identities, and the engine's retention is
// a fixed-capacity, allocation-free structure. A ClientHello1 offering more
// identities than `max_retry_psk_identities` is therefore rejected with
// TooManyPskIdentities before the HelloRetryRequest is emitted — an explicit
// documented admission bound, not a silent claim of support beyond it. The
// bound applies only when a retry is actually needed: with a usable key_share
// the server never retains CH1 identities and any count is fine.
test "acceptClientHello: bounded PSK identity admission before HelloRetryRequest" {
    const client_keypair: x25519.KeyPair = .generate();
    var identities: [max_retry_psk_identities + 1]TestPskOffer = undefined;
    for (&identities, 0..) |*offer, i| {
        // One-byte distinct opaque identities, all unknown to this server
        // (no psk_lookup configured).
        offer.* = .{ .identity = &([_]u8{@intCast(i + 1)}) };
    }

    // No usable key_share: the server would have to retain all 9 identities
    // across the retry, exceeding the fixed capacity — reject before the HRR.
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var harness: RetryPskHarness = .{};
    const ch1_record = try harness.buildCh1Record(client_keypair, &identities, 0, 0x6a6a);
    try testing.expectError(
        error.TooManyPskIdentities,
        server.acceptClientHello(ch1_record, &harness.out),
    );
    try testing.expectEqual(.wait_ch, server.state);

    // Usable key_share: no retry, no retention — the same offer count is
    // fine and the handshake proceeds (no PSK selected, full DHE).
    var server2: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server2.deinit();
    const ch1_usable = try harness.buildCh1Record(
        client_keypair,
        &identities,
        0,
        @backingInt(firstFlightGroupForTest()),
    );
    _ = try server2.acceptClientHello(ch1_usable, &harness.out);
    try testing.expectEqual(.wait_client_finished, server2.state);
    try testing.expect(server2.selected_psk == null);
}

// RFC 8446 §4.1.2, §4.2.11.2 — an identity the server's PskLookup cannot
// resolve is not automatically removable: the offered binder length is the
// hash output of the PSK's cipher suite, so an unknown identity whose binder
// length matches the HelloRetryRequest suite's hash claims compatibility and
// must be retained in ClientHello2 just like a lookup-resolved one.
test "acceptClientHello: rejects removal of an unknown identity whose binder claims the HRR hash" {
    const psk_compatible: [32]u8 = @splat(0x33);
    const identity_compatible = [_]u8{0x33};
    const identity_unknown = [_]u8{0x99};
    // The lookup resolves only identity_compatible; identity_unknown is
    // offered with a 32-byte binder, i.e. claiming a SHA-256 PSK.
    var table: RetryPskTable = .{ .entries = &.{
        .{
            .identity = &identity_compatible,
            .psk = &psk_compatible,
            .cipher_suite = .aes_128_gcm_sha256,
        },
    } };
    const client_keypair: x25519.KeyPair = .generate();

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supportSuites(&.{.aes_128_gcm_sha256});

    var harness: RetryPskHarness = .{};
    try harness.sendCh1(&server, client_keypair, &.{
        .{ .identity = &identity_unknown },
        .{ .identity = &identity_compatible },
    });
    const offers = [_]TestPskOffer{.{ .identity = &identity_compatible }};
    const ch2 = try harness.buildCh2(client_keypair, &offers, 0);
    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out),
    );
}

// RFC 8446 §4.2.11 — the identities vector must contain whole PskIdentity
// entries. A trailing slack byte is malformed, and the regression it guards
// is the #103-review P0/P1 usize-underflow: the entry-header read was
// bounds-checked against the whole ext_data (binders included), so the slack
// byte let it read past the identities-vector end and the
// `vector_end - pos` bounds check underflowed. Wire-reachable from both new
// call sites (HRR-time identity capture) — red run: integer-overflow panic.
test "acceptClientHello: HRR path rejects a slack-byte identities vector in CH1" {
    const client_keypair: x25519.KeyPair = .generate();
    // No psk_lookup: PSK selection is skipped, so the malformed vector first
    // reaches the HRR-time identity capture.
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var harness: RetryPskHarness = .{};
    const ch1_record = try harness.buildCh1Record(
        client_keypair,
        &.{.{ .identity = "a" }},
        1,
        0x6a6a,
    );
    try testing.expectError(
        error.UnexpectedEof,
        server.acceptClientHello(ch1_record, &harness.out),
    );
    try testing.expectEqual(.wait_ch, server.state);
}

// RFC 8446 §4.2.11 — same slack-byte malformation, but in ClientHello2,
// where the identity-continuity check is the first consumer of the
// identities vector. Red run: integer-overflow panic in the continuity
// iterator.
test "acceptClientHello: HRR path rejects a slack-byte identities vector in CH2" {
    const client_keypair: x25519.KeyPair = .generate();
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var harness: RetryPskHarness = .{};
    try harness.sendCh1(&server, client_keypair, &.{.{ .identity = "a" }});
    const offers = [_]TestPskOffer{.{ .identity = "a" }};
    const ch2 = try harness.buildCh2(client_keypair, &offers, 1);
    try testing.expectError(
        error.UnexpectedEof,
        server.acceptClientHello(harness.frameCh2(ch2.msg), &harness.out),
    );
}

// RFC 8446 §4.2.11 — same slack-byte malformation on the ordinary (no-HRR)
// PSK selection path: selectPskWithTranscript walks the identities vector on
// every ClientHello offering pre_shared_key when a psk_lookup is configured.
// The identity is unknown to the lookup so iteration continues into the
// slack byte. Red run: integer-overflow panic (the #103-review P1 sibling
// underflow, pre-existing on the default resumption path).
test "acceptClientHello: PSK selection rejects a slack-byte identities vector" {
    const client_keypair: x25519.KeyPair = .generate();
    // Empty table: the lookup resolves nothing, so the walk reaches the
    // slack byte instead of returning on a verified binder.
    var table: RetryPskTable = .{ .entries = &.{} };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &table, .lookup = RetryPskTable.lookup },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var harness: RetryPskHarness = .{};
    const ch1_record = try harness.buildCh1Record(
        client_keypair,
        &.{.{ .identity = "a" }},
        1,
        @backingInt(firstFlightGroupForTest()),
    );
    try testing.expectError(
        error.UnexpectedEof,
        server.acceptClientHello(ch1_record, &harness.out),
    );
}

// RFC 8446 §4.1.4 — ClientHello2 must contain a key share for the group named
// by the HelloRetryRequest.
test "acceptClientHello: rejects ClientHello2 that ignores HRR selected group" {
    const client_keypair: x25519.KeyPair = .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    const first_group = firstFlightGroupForTest();
    var ch1_buf: [768]u8 = undefined;
    const ch1 = (try client_hello.encodeRetry(&ch1_buf, .{
        .random = .zero,
        .x25519_public_key = client_keypair.public_key,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = first_group,
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    patchClientHelloKeyShareGroup(ch1, 0x6a6a);
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var out: [512]u8 = undefined;
    _ = try server.acceptClientHello(ch1_record[0 .. frame.header_len + ch1.len], &out);

    const wrong_group: NamedGroup = if (first_group == .x25519) .secp256r1 else .secp384r1;
    var ch2_buf: [768]u8 = undefined;
    const ch2 = (try client_hello.encodeRetry(&ch2_buf, .{
        .random = .zero,
        .x25519_public_key = client_keypair.public_key,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = wrong_group,
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    var ch2_record: [1024]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(ch2.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..ch2.len], ch2);

    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(ch2_record[0 .. frame.header_len + ch2.len], &out),
    );
}

// RFC 8446 §4.1.4 — ClientHello2 key_share must contain exactly one
// KeyShareEntry matching the group selected by HelloRetryRequest.
test "acceptClientHello: rejects ClientHello2 with extra key share" {
    const client_keypair: x25519.KeyPair = .generate();
    const client_p256 = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_a));
    const client_p384 = try p384.KeyPair.generateDeterministic(.init(test_p384_seed_a));
    var ch1_buf: [768]u8 = undefined;
    const ch1 = (try client_hello.encodeRetry(&ch1_buf, .{
        .random = .zero,
        .x25519_public_key = client_keypair.public_key,
        .p256_public_key = client_p256.public_key,
        .p384_public_key = client_p384.public_key,
        .selected_group = firstFlightGroupForTest(),
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    patchClientHelloKeyShareGroup(ch1, 0x6a6a);
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var out: [512]u8 = undefined;
    _ = try server.acceptClientHello(ch1_record[0 .. frame.header_len + ch1.len], &out);

    var ch2_buf: [1024]u8 = undefined;
    const ch2 = try client_hello.encode(&ch2_buf, .{
        .random = .zero,
        .public_key = client_keypair.public_key,
        .public_key_p256 = client_p256.public_key,
        .public_key_p384 = client_p384.public_key,
        .server_name = null,
        .alpn_protocols = &.{},
    });
    var ch2_record: [1536]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(ch2.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..ch2.len], ch2);

    try testing.expectError(
        error.IllegalParameter,
        server.acceptClientHello(ch2_record[0 .. frame.header_len + ch2.len], &out),
    );
}

test "acceptClientHello: HRR sends at most one compatibility ChangeCipherSpec" {
    const client_keypair: x25519.KeyPair = .generate();
    const session_id: [4]u8 = .{ 0xa0, 0xa1, 0xa2, 0xa3 };
    var ch1_buf: [512]u8 = undefined;
    const ch1 = try encodeClientHelloForTest(&ch1_buf, client_keypair.public_key, null, &.{});
    var compat_ch1_buf: [544]u8 = undefined;
    const compat_ch1 = compatibilityClientHello(&compat_ch1_buf, ch1, &session_id);
    var hrr_ch1_buf: [544]u8 = undefined;
    const hrr_ch1 = clientHelloWithKeyShareGroup(
        &hrr_ch1_buf,
        compat_ch1,
        0x6a6a,
    );
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(hrr_ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..hrr_ch1.len], hrr_ch1);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var hrr_out: [256]u8 = undefined;
    const hrr_record = try server.acceptClientHello(
        ch1_record[0 .. frame.header_len + hrr_ch1.len],
        &hrr_out,
    );
    try testing.expectEqual(.wait_ch, server.state);
    try testing.expect(!server.needsServerFlight());

    const hrr_hdr = try frame.parseHeader(hrr_record);
    try testing.expectEqual(.handshake, hrr_hdr.content_type);
    const hrr = try server_hello.parseHelloRetryRequestWithSessionIdEcho(
        hrr_record[frame.header_len..][0..hrr_hdr.length()],
        &session_id,
    );
    try testing.expectEqual(firstFlightGroupForTest(), hrr.selected_group.?);
    const hrr_ccs_offset = frame.header_len + @as(usize, hrr_hdr.length());
    try testing.expectEqual(hrr_ccs_offset + compatibility_ccs_len, hrr_record.len);

    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectEqual(Event.none, try server.handleRecord(&ccs, &hrr_out));

    var ch2_record: [1024]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(compat_ch1.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..compat_ch1.len], compat_ch1);
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch2_record[0 .. frame.header_len + compat_ch1.len],
        &sh_out,
    );
    try testing.expectEqual(.wait_client_finished, server.state);
    try testing.expect(server.needsServerFlight());
    const sh_hdr = try frame.parseHeader(sh_record);
    try testing.expectEqual(.handshake, sh_hdr.content_type);
    var sh: server_hello.ServerHello = undefined;
    _ = try server_hello.parseWithSessionIdEcho(
        sh_record[frame.header_len..][0..sh_hdr.length()],
        &session_id,
        &sh,
    );
    // RFC 8446 Appendix D.4 — the server sends at most one compatibility CCS;
    // this path sent it after HRR, so ServerHello carries no second CCS.
    try testing.expectEqual(frame.header_len + @as(usize, sh_hdr.length()), sh_record.len);
}

test "acceptClientHello: emits compatibility ChangeCipherSpec for non-empty legacy_session_id" {
    const client_keypair: x25519.KeyPair = .generate();
    const session_id: [4]u8 = .{ 0xa0, 0xa1, 0xa2, 0xa3 };
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var compat_ch_buf: [544]u8 = undefined;
    const compat_ch = compatibilityClientHello(&compat_ch_buf, ch, &session_id);

    var record: [1024]u8 = undefined;
    const record_header: frame.Header = .init(.handshake, @intCast(compat_ch.len));
    record_header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..compat_ch.len], compat_ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    const written = try hs.acceptClientHello(
        record[0 .. frame.header_len + compat_ch.len],
        &out,
    );

    const sh_hdr = try frame.parseHeader(written);
    try testing.expectEqual(.handshake, sh_hdr.content_type);
    const ccs_offset = frame.header_len + @as(usize, sh_hdr.length());
    try testing.expectEqual(ccs_offset + compatibility_ccs_len, written.len);
    var sh_result: server_hello.ServerHello = undefined;
    _ = try server_hello.parseWithSessionIdEcho(
        written[frame.header_len..][0..sh_hdr.length()],
        &session_id,
        &sh_result,
    );

    const ccs = written[ccs_offset..];
    const ccs_hdr = try frame.parseHeader(ccs);
    try testing.expectEqual(.change_cipher_spec, ccs_hdr.content_type);
    try testing.expectEqual(@as(u16, 1), ccs_hdr.length());
    try testing.expectEqual(@as(u8, 0x01), ccs[frame.header_len]);
}

test "sendAnonymousFlightForTest: client decrypts EncryptedExtensions and Finished" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{"h2"},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server_config = try testConfig(server_keypair);
    server_config.keypairs.p256 = try .generateDeterministic(.init(@splat(0x54)));
    var server: ServerHandshake = .init(.{}, server_config);
    defer server.deinit();
    server.supportAlpn(&.{"h2"});
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var client: ClientHandshake = .init(.{
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.offerAlpn(&.{"h2"});
    client.injectClientHello(ch);
    try client.processServerHello(sh_record[frame.header_len..]);

    var flight_out: [512]u8 = undefined;
    const flight_record = try server.sendAnonymousFlightForTest(&flight_out);
    const dec = try client.rx.decrypt(flight_out[0..flight_record.len]);
    try testing.expectEqual(.handshake, dec.content_type);

    var hr: HandshakeReader = .init(dec.content);
    const ee = (try hr.next()).?;
    try testing.expectEqual(.encrypted_extensions, ee.type);
    const parsed_ee = try encrypted_extensions.parse(ee.raw, &.{"h2"}, .{});
    try testing.expectEqualStrings("h2", parsed_ee.alpn_protocol.?);
    var transcript: Sha256 = .init(.{});
    transcript.update(ch);
    transcript.update(sh_record[frame.header_len..]);
    transcript.update(ee.raw);

    const fin = (try hr.next()).?;
    try testing.expectEqual(.finished, fin.type);
    const th = transcript.peek();
    switch (server.suite_state) {
        .sha256 => |s| try finished.verify(Sha256, fin.raw, &s.server_finished_key.data, &th),
        .sha384 => unreachable,
        else => unreachable,
    }
}

// RFC 8446 §4.3-§4.4 — configured server flight is emitted exactly once and
// remains protected by the pending-write latch.
test "sendPreparedServerFlight: credentials and pending write are enforced" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server_without_credentials: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server_without_credentials.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server_without_credentials.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var flight_out: [4096]u8 = undefined;
    try testing.expectError(
        error.MissingServerCredentials,
        server_without_credentials.sendPreparedServerFlight(&flight_out),
    );

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    try server.setCredentials(&.{serverEcdsaCertDer()}, signer.signer());
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    server.pending_write.mark();
    try testing.expectError(error.PendingWrite, server.sendPreparedServerFlight(&flight_out));
    server.completeWrite();

    const flight_record = (try server.sendPreparedServerFlight(&flight_out)).?;
    try testing.expect(flight_record.len > frame.header_len);
    try testing.expectError(error.PendingWrite, server.sendPreparedServerFlight(&flight_out));
    server.completeWrite();
    try testing.expectEqual(
        @as(?[]const u8, null),
        try server.sendPreparedServerFlight(&flight_out),
    );
}

// RFC 8446 §4.4.4 — if server-flight record encryption fails, the peer never
// observes Finished, so the server must retain its handshake write key and
// clear the uncommitted application secret. A subsequent fatal alert remains
// decryptable by the client in its pre-Finished epoch.
test "sendPreparedServerFlight: encryption failure preserves handshake write epoch" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var client_out: [1024]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    try server.setCredentials(&.{serverEcdsaCertDer()}, signer_api);
    var server_sh: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_sh);
    try client.processServerHello(sh_record[frame.header_len..]);

    // The certificate makes the encoded flight larger than one record header,
    // so encryption cannot fit while flight assembly itself still succeeds.
    var plaintext: [4096]u8 = undefined;
    var full_out: [4096]u8 = undefined;
    try testing.expectError(
        error.BufferTooShort,
        server.sendCertificateChainFlight(
            .init(&.{serverEcdsaCertDer()}),
            signer_api,
            &plaintext,
            full_out[0..frame.header_len],
        ),
    );
    // Flight assembly advanced the transcript. Retrying would emit a duplicate
    // Finished and reuse the handshake write nonce, so every public path is
    // one-shot after assembly begins even when no record was produced.
    try testing.expect(server.server_flight_sent);
    try testing.expectEqual(
        @as(?[]const u8, null),
        try server.sendPreparedServerFlight(&full_out),
    );
    try testing.expectEqual(Suite.sha256, std.meta.activeTag(server.suite_state));
    try testing.expectEqualSlices(
        u8,
        &(@as([hkdf.HkdfSha256.prk_len]u8, @splat(0))),
        &server.suite_state.sha256.server_app_secret.data,
    );

    const alert_record = try server.sendAlert(.internal_error, &full_out);
    try testing.expectError(
        error.PeerAlert,
        client.handleRecord(full_out[0..alert_record.len], &client_out),
    );
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .internal_error }),
        client.lastPeerAlert(),
    );
}

test "sendAuthenticatedFlight: client decrypts authenticated server flight" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{"h2"},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    server.supportAlpn(&.{"h2"});
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{testCertDer()},
        signer_api,
        &plaintext,
        &flight_out,
    );
    try testing.expect(server.server_flight_sent);
    try testing.expectEqual(
        @as(?[]const u8, null),
        try server.sendPreparedServerFlight(&flight_out),
    );

    var client: ClientHandshake = .init(.{
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.offerAlpn(&.{"h2"});
    client.injectClientHello(ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    const dec = try client.rx.decrypt(flight_out[0..flight_record.len]);
    try testing.expectEqual(.handshake, dec.content_type);

    var hr: HandshakeReader = .init(dec.content);
    try testing.expectEqual(.encrypted_extensions, (try hr.next()).?.type);
    try testing.expectEqual(.certificate, (try hr.next()).?.type);
    try testing.expectEqual(.certificate_verify, (try hr.next()).?.type);
    try testing.expectEqual(.finished, (try hr.next()).?.type);
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());
}

// RFC 8446 §4.3.2 — when client authentication is configured, the server's
// authenticated flight sends CertificateRequest between EncryptedExtensions
// and Certificate.
test "sendAuthenticatedFlight: optional client auth sends CertificateRequest" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(
        .{
            .client_auth = .optional,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
        },
    );
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{testCertDer()},
        signer.signer(),
        &plaintext,
        &flight_out,
    );

    var client: ClientHandshake = .init(.{
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    client.injectClientHello(ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    const dec = try client.rx.decrypt(flight_out[0..flight_record.len]);

    var hr: HandshakeReader = .init(dec.content);
    try testing.expectEqual(.encrypted_extensions, (try hr.next()).?.type);
    const cr = (try hr.next()).?;
    try testing.expectEqual(.certificate_request, cr.type);
    _ = try certificate_request.parse(cr.raw);
    try testing.expectEqual(.certificate, (try hr.next()).?.type);
    try testing.expectEqual(.certificate_verify, (try hr.next()).?.type);
    try testing.expectEqual(.finished, (try hr.next()).?.type);
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());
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

fn expectHandshakeSecretsZero(server: *const ServerHandshake) !void {
    switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| {
            try testing.expect(mem.allEqual(u8, mem.asBytes(&s.handshake_secret), 0));
            try testing.expect(mem.allEqual(u8, mem.asBytes(&s.client_finished_key), 0));
            try testing.expect(mem.allEqual(u8, mem.asBytes(&s.server_finished_key), 0));
        },
        else => unreachable,
    }
}

fn connectedTestServer() !ServerHandshake {
    return connectedTestServerConfigure(null);
}

/// `recognized_suite`, when set, replaces the offered vector with unknown
/// code points around that suite before acceptance.
fn connectedTestServerConfigure(recognized_suite: ?CipherSuite) !ServerHandshake {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    if (recognized_suite != null) patchClientHelloCipherSuites(ch, recognized_suite);
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    errdefer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &s.client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, fin, &fin_wire);
    try server.processClientFinished(fin_wire[0..fin_record.len]);
    try expectHandshakeSecretsZero(&server);
    return server;
}

test "traffic secrets: server retains handshake and application secrets on request" {
    var store: traffic_secrets.TrafficSecrets = .init();
    defer store.secureZero();

    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var config = try testConfig(server_keypair);
    config.traffic_secrets = &store;
    var server: ServerHandshake = .init(.{}, config);

    // Without a request the accessor refuses rather than answering zeros.
    var unrequested: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer unrequested.deinit();
    try testing.expectError(error.NotRetained, unrequested.trafficSecrets());

    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    const after_ch = try server.trafficSecrets();
    try testing.expect(after_ch.client_handshake != null);
    try testing.expect(after_ch.server_handshake != null);
    try testing.expect(after_ch.client_application == null);
    try testing.expectEqual(@as(u8, 32), after_ch.len);

    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);
    try testing.expect((try server.trafficSecrets()).server_application != null);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &s.client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, fin, &fin_wire);
    try server.processClientFinished(fin_wire[0..fin_record.len]);

    const done = try server.trafficSecrets();
    try testing.expect(done.client_application != null);
    try testing.expect(done.server_application != null);

    // Lent memory is never wiped by the engine.
    server.deinit();
    try testing.expect(store.client_application != null);
}

/// A deterministic server that has sent its flight and awaits the client
/// Finished, with traffic-secret retention optionally enabled.
fn awaitingClientFinishedServer(
    keep: ?*traffic_secrets.TrafficSecrets,
) !ServerHandshake {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var config = try testConfig(server_keypair);
    config.traffic_secrets = keep;
    var server: ServerHandshake = .init(.{}, config);
    errdefer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);
    return server;
}

test "processClientFinishedMessage: the bare entry reaches the same state" {
    var record_store: traffic_secrets.TrafficSecrets = .init();
    defer record_store.secureZero();
    var message_store: traffic_secrets.TrafficSecrets = .init();
    defer message_store.secureZero();

    var by_record = try awaitingClientFinishedServer(&record_store);
    defer by_record.deinit();
    var by_message = try awaitingClientFinishedServer(&message_store);
    defer by_message.deinit();

    // One client Finished, built from the shared deterministic transcript.
    var fin_plain: [64]u8 = undefined;
    const fin = switch (by_record.suite_state) {
        inline .sha256, .sha384 => |*arm| blk: {
            const th = arm.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(arm.transcript),
                &fin_plain,
                &arm.client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    var client_tx = try by_record.rx.clone();
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, fin, &fin_wire);

    try by_record.processClientFinished(fin_wire[0..fin_record.len]);
    try by_message.processClientFinishedMessage(fin);

    // Both entries are the same state machine: identical negotiated state and
    // identical application traffic secrets.
    try testing.expect(by_record.isConnected());
    try testing.expect(by_message.isConnected());
    try testing.expectEqual(by_record.cipherSuite(), by_message.cipherSuite());
    const record_secrets = try by_record.trafficSecrets();
    const message_secrets = try by_message.trafficSecrets();
    try testing.expectEqualSlices(
        u8,
        record_secrets.client_application.?.bytes(),
        message_secrets.client_application.?.bytes(),
    );
    try testing.expectEqualSlices(
        u8,
        record_secrets.server_application.?.bytes(),
        message_secrets.server_application.?.bytes(),
    );
}

/// Same as connectedTestServer, but negotiating TLS_AES_256_GCM_SHA384: the
/// offered vector keeps its length and carries one recognized SHA-384 suite
/// plus unknown code points the server ignores (RFC 8446 §4.1.2, §9.3).
fn connectedTestServerSha384() !ServerHandshake {
    return connectedTestServerConfigure(.aes_256_gcm_sha384);
}

const ConnectedTestPair = struct {
    client: ClientHandshake,
    server: ServerHandshake,
};

// The positive path: both sides send an opaque extension, both require it, and
// both read what the other sent. This is the shape QUIC transport parameters
// will use; tls never looks inside the bytes.
test "extras: both directions carry an opaque extension end to end" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    const client_bytes = [_]u8{ 0xc1, 0xc2, 0xc3 };
    const server_bytes = [_]u8{ 0x51, 0x52 };

    var client_slots: [4]extension_type.ExtraExtension = undefined;
    var server_slots: [4]extension_type.ExtraExtension = undefined;
    var client_sink: encrypted_extensions.ExtensionSink = .init(&client_slots);
    var server_sink: encrypted_extensions.ExtensionSink = .init(&server_slots);

    const client_extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &client_bytes },
    };
    const server_extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &server_bytes },
    };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .extra_extensions = &client_extras,
        .required_extensions = &.{0x0039},
        .peer_extensions = &client_sink,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_out: [1024]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server_config = try testConfig(server_keypair);
    server_config.required_extensions = &.{0x0039};
    server_config.extra_extensions = &server_extras;
    server_config.peer_extensions = &server_sink;

    var server: ServerHandshake = .init(.{}, server_config);
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);

    // The server saw the client's bytes, verbatim.
    try testing.expectEqual(@as(usize, 1), server_sink.slice().len);
    try testing.expectEqualSlices(u8, &client_bytes, server_sink.slice()[0].data);

    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);

    // And the client saw the server's.
    try testing.expectEqual(@as(usize, 1), client_sink.slice().len);
    try testing.expectEqualSlices(u8, &server_bytes, client_sink.slice()[0].data);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
}

// A server that requires an extension the ClientHello omits fails with the
// type named, so the caller can say which extension was missing rather than
// logging a generic protocol error. The peer would see `missing_extension`.
test "required extension: a server that requires one refuses a ClientHello without it" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x91)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x92)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var config = try testConfig(server_keypair);
    config.required_extensions = &.{0x0039};
    var server: ServerHandshake = .init(.{}, config);
    defer server.deinit();

    var out: [256]u8 = undefined;
    try testing.expectError(
        error.MissingRequiredExtension,
        server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &out),
    );
    try testing.expectEqual(@as(u16, 0x0039), server.missingExtension());
}

// The client side of the same rule: the server's EncryptedExtensions must carry
// what this client required.
test "required extension: a client that requires one rejects a server that omits it" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .required_extensions = &.{0x0039},
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_out: [1024]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );

    try testing.expectError(
        error.MissingRequiredExtension,
        client.handleRecord(server_out[0..flight_record.len], &client_out),
    );
    try testing.expectEqual(@as(u16, 0x0039), client.missingExtension());
}

fn connectedTestPair() !ConnectedTestPair {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    errdefer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_out: [1024]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    errdefer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer_api,
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try expectHandshakeSecretsZero(&server);

    return .{ .client = client, .server = server };
}

// RFC 8446 §4.6.1, §7.1 — the server derives the ticket PSK from the transcript
// through client Finished, emits one encrypted post-handshake record, and the
// client independently derives the same caller-storable PSK from that record.
test "NewSessionTicket emission derives matching client and server PSKs" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    try testing.expectEqualSlices(u8, &.{0}, &prepared.ticket_nonce);

    const tx_before = pair.server.txKtlsInfo();
    var server_out: [512]u8 = undefined;
    const record = try pair.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "opaque-ticket",
        },
        &server_out,
    );
    try testing.expect(pair.server.hasPendingWrite());
    const tx_after = pair.server.txKtlsInfo();
    try testing.expectEqual(
        mem.readInt(u64, &tx_before.rec_seq, .big) + 1,
        mem.readInt(u64, &tx_after.rec_seq, .big),
    );

    var client_out: [128]u8 = undefined;
    const event = try pair.client.handleRecord(server_out[0..record.len], &client_out);
    const nst = switch (event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    try testing.expectEqual(@as(u32, 3600), nst.ticket_lifetime);
    try testing.expectEqual(@as(u32, 0x12345678), nst.ticket_age_add);
    try testing.expectEqualSlices(u8, &prepared.ticket_nonce, nst.ticket_nonce);
    try testing.expectEqualStrings("opaque-ticket", nst.ticket);
    try testing.expectEqual(@as(?u32, null), nst.max_early_data_size);

    var session = try pair.client.deriveSessionTicket(nst);
    defer session.secureZero();
    try testing.expectEqual(prepared.cipher_suite, session.cipher_suite);
    try testing.expectEqualSlices(u8, prepared.psk.constSlice(), session.psk.constSlice());
    pair.server.completeWrite();
}

// RFC 8446 §4.6.1 — a prepared PSK belongs to exactly one pending nonce. A
// stale object cannot emit or discard the current ticket obligation.
test "NewSessionTicket emission rejects stale prepared PSK objects" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    var stale = prepared;
    defer stale.secureZero();
    stale.ticket_nonce[0] += 1;

    var out: [256]u8 = @splat(0xaa);
    try testing.expectError(
        error.InvalidTicketPsk,
        pair.server.sendNewSessionTicket(
            &stale,
            .{
                .ticket_lifetime = 3600,
                .ticket_age_add = 0x12345678,
                .ticket = "opaque-ticket",
            },
            &out,
        ),
    );
    try testing.expect(mem.allEqual(u8, &out, 0xaa));
    try testing.expect(pair.server.hasPendingTicket());
    try testing.expectError(error.InvalidTicketPsk, pair.server.discardTicketPsk(&stale));
    try pair.server.discardTicketPsk(&prepared);
}

// RFC 8446 §4.2.11, §4.6.1, §7.1 — a tls-issued ticket resumes against a
// tls server, and the resumed connection can derive and emit a fresh ticket.
test "server-issued NewSessionTicket resumes and can be renewed" {
    var initial = try connectedTestPair();
    defer initial.client.deinit();
    defer initial.server.deinit();

    var first_psk = try initial.server.deriveTicketPsk();
    defer first_psk.secureZero();
    var initial_server_out: [256]u8 = undefined;
    const first_record = try initial.server.sendNewSessionTicket(
        &first_psk,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "issued-by-tls",
        },
        &initial_server_out,
    );
    var initial_client_out: [64]u8 = undefined;
    const first_event = try initial.client.handleRecord(
        initial_server_out[0..first_record.len],
        &initial_client_out,
    );
    const first_nst = switch (first_event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    var session = try initial.client.deriveSessionTicket(first_nst);
    defer session.secureZero();
    initial.server.completeWrite();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&session, &client_out, false);
    client.completeWrite();

    const Lookup = struct {
        const Context = struct {
            identity: []const u8,
            psk: []const u8,
            cipher_suite: CipherSuite,
        };
        fn lookup(context: *anyopaque, identity: []const u8) ?PskEntry {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, identity, ctx.identity)) return null;
            return PskEntry.init(ctx.psk, ctx.cipher_suite);
        }
    };
    var lookup_context: Lookup.Context = .{
        .identity = session.identity.constSlice(),
        .psk = session.psk.constSlice(),
        .cipher_suite = session.cipher_suite,
    };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supportSuites(&.{session.cipher_suite});

    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.selected_psk != null);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const handshake_event = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (handshake_event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expect(server.isResumed());

    var renewed_psk = try server.deriveTicketPsk();
    defer renewed_psk.secureZero();
    try testing.expect(!mem.eql(
        u8,
        first_psk.psk.constSlice(),
        renewed_psk.psk.constSlice(),
    ));
    const renewed_record = try server.sendNewSessionTicket(
        &renewed_psk,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x87654321,
            .ticket = "renewed-by-tls",
        },
        &server_out,
    );
    const renewed_event = try client.handleRecord(
        server_out[0..renewed_record.len],
        &client_out,
    );
    const renewed_nst = switch (renewed_event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    var renewed_session = try client.deriveSessionTicket(renewed_nst);
    defer renewed_session.secureZero();
    try testing.expectEqualSlices(
        u8,
        renewed_psk.psk.constSlice(),
        renewed_session.psk.constSlice(),
    );
}

// RFC 8446 §4.6.1 — ticket nonces and derived PSKs are unique per connection,
// and server emission is bounded to the 32-ticket receive limit tls enforces.
test "NewSessionTicket emission owns unique bounded nonces" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var previous_psk: [48]u8 = undefined;
    var previous_psk_len: usize = 0;
    var server_out: [256]u8 = undefined;
    var client_out: [64]u8 = undefined;
    for (0..max_new_session_tickets) |i| {
        var prepared = try pair.server.deriveTicketPsk();
        defer prepared.secureZero();
        try testing.expectEqual(@as(u8, @intCast(i)), prepared.ticket_nonce[0]);
        if (i != 0) {
            try testing.expect(!mem.eql(
                u8,
                previous_psk[0..previous_psk_len],
                prepared.psk.constSlice(),
            ));
        }
        previous_psk_len = prepared.psk.len;
        @memcpy(previous_psk[0..previous_psk_len], prepared.psk.constSlice());

        const identity = [_]u8{@intCast(i)};
        const record = try pair.server.sendNewSessionTicket(
            &prepared,
            .{
                .ticket_lifetime = 60,
                .ticket_age_add = @intCast(i),
                .ticket = &identity,
            },
            &server_out,
        );
        pair.server.completeWrite();
        const event = try pair.client.handleRecord(server_out[0..record.len], &client_out);
        const nst = switch (event) {
            .new_session_ticket => |ticket| ticket,
            else => return error.UnexpectedEvent,
        };
        try testing.expectEqual(@as(u32, @intCast(i)), nst.ticket_age_add);
    }
    try testing.expectError(
        error.TooManyNewSessionTickets,
        pair.server.deriveTicketPsk(),
    );
}

// RFC 8446 §4.6.1, §4.6.3 — a prepared ticket obeys the common write latch,
// waits behind an owed KeyUpdate response, and cannot cross the kTLS TX boundary.
test "NewSessionTicket emission enforces write and kTLS ordering" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    const params: TicketParams = .{
        .ticket_lifetime = 60,
        .ticket_age_add = 1,
        .ticket = "ticket",
    };
    var out: [128]u8 = undefined;

    pair.server.pending_write.mark();
    try testing.expectError(
        error.PendingWrite,
        pair.server.sendNewSessionTicket(&prepared, params, &out),
    );
    pair.server.completeWrite();

    pair.server.key_update_obligation = .response_owed;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        pair.server.sendNewSessionTicket(&prepared, params, &out),
    );
    pair.server.key_update_obligation = .none;

    try testing.expectError(error.PendingTicket, pair.server.markKtlsTxInstalled());
    try pair.server.discardTicketPsk(&prepared);
    try pair.server.markKtlsTxInstalled();
    try testing.expectError(error.KtlsTxActive, pair.server.deriveTicketPsk());
    try testing.expectError(
        error.KtlsTxActive,
        pair.server.sendNewSessionTicket(&prepared, params, &out),
    );
}

// RFC 8446 §4.6.1 — encoding failures neither consume the prepared ticket nor
// advance the application write sequence, so the caller may correct and retry.
test "NewSessionTicket emission preserves state on encoding failure" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    const tx_before = pair.server.txKtlsInfo();

    var short_out: [RecordLayer.overhead]u8 = @splat(0xa5);
    const short_before = short_out;
    try testing.expectError(
        error.BufferTooShort,
        pair.server.sendNewSessionTicket(
            &prepared,
            .{
                .ticket_lifetime = 60,
                .ticket_age_add = 1,
                .ticket = "retry",
            },
            &short_out,
        ),
    );
    try testing.expectEqualSlices(u8, &short_before, &short_out);
    try testing.expect(pair.server.hasPendingTicket());
    try testing.expect(!pair.server.hasPendingWrite());
    try testing.expectEqual(tx_before, pair.server.txKtlsInfo());

    var too_large: [max_ticket_identity_len + 1]u8 = @splat(0);
    var out: [max_out_len]u8 = undefined;
    try testing.expectError(
        error.TicketTooLong,
        pair.server.sendNewSessionTicket(
            &prepared,
            .{
                .ticket_lifetime = 60,
                .ticket_age_add = 1,
                .ticket = &too_large,
            },
            &out,
        ),
    );
    try testing.expect(pair.server.hasPendingTicket());
    try testing.expect(!pair.server.hasPendingWrite());
    try testing.expectEqual(tx_before, pair.server.txKtlsInfo());

    const record = try pair.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 60,
            .ticket_age_add = 2,
            .ticket = "retry",
        },
        &out,
    );
    try testing.expect(record.len > RecordLayer.overhead);
}

// RFC 8446 §4.6.1 — abandoning a prepared ticket burns its nonce and erases
// its PSK so a later ticket cannot accidentally reuse that key material.
test "discardTicketPsk burns nonce and erases key material" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();

    var discarded = try pair.server.deriveTicketPsk();
    try pair.server.discardTicketPsk(&discarded);
    try testing.expect(mem.allEqual(u8, mem.asBytes(&discarded), 0));

    var next = try pair.server.deriveTicketPsk();
    defer next.secureZero();
    try testing.expectEqual(@as(u8, 1), next.ticket_nonce[0]);
}

// RFC 8446 §4.4.2, §4.4.4 — when the server requests client authentication
// and the client has no credentials, optional client auth accepts an empty
// Certificate followed by Finished.
test "processClientFinished: optional client auth accepts empty Certificate" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_out: [1024]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .optional,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };

    var inspect_rx = try server.rx.clone();
    defer inspect_rx.deinit();
    var inspect_buf: [1024]u8 = undefined;
    @memcpy(inspect_buf[0..client_finished_record.len], client_finished_record);
    const dec = try inspect_rx.decrypt(inspect_buf[0..client_finished_record.len]);
    var hr: HandshakeReader = .init(dec.content);
    const cert = (try hr.next()).?;
    try testing.expectEqual(.certificate, cert.type);
    try testing.expectEqual(.empty, try certificate.parseClientCertificate(cert.raw, &.{}));
    try testing.expectEqual(.finished, (try hr.next()).?.type);
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());

    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expectEqual(.connected, server.state);
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
    try testing.expectEqual(@as(?Certificate.Parsed, null), server.clientCertificate());
}

// RFC 8446 §4.4.2 — a server that requires client authentication rejects an
// empty client Certificate with certificate_required.
test "processClientFinished: required client auth rejects empty Certificate" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_out: [1024]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var handshake_tx = try server.tx.clone();
    defer handshake_tx.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    try testing.expectError(
        error.ClientCertificateRequired,
        server.processClientFinished(client_out[0..client_finished_record.len]),
    );
    try testing.expectEqual(.wait_client_finished, server.state);

    // RFC 8446 §4.4.4 — records after the server Finished, including alerts
    // rejecting client authentication, use application traffic keys even
    // though the client flight was received with the handshake read key.
    const alert_record = try server.sendAlert(.certificate_required, &server_out);
    var handshake_copy: [64]u8 = undefined;
    @memcpy(handshake_copy[0..alert_record.len], alert_record);
    try testing.expectError(
        error.AuthenticationFailed,
        handshake_tx.decrypt(handshake_copy[0..alert_record.len]),
    );
    try testing.expectError(
        error.PeerAlert,
        client.handleRecord(server_out[0..alert_record.len], &client_out),
    );
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .certificate_required }),
        client.lastPeerAlert(),
    );
}

// RFC 8446 §4.4.2, §4.4.3, §4.4.4 — required client auth with real client
// credentials: the client sends Certificate (chain) + CertificateVerify, the
// server verifies the CertificateVerify against the client leaf public key and
// accepts the handshake. insecure_no_client_chain_anchor is set so the
// self-signed fixture chain is accepted without a trust bundle; the
// CertificateVerify still proves possession of the private key. This exercises
// the client sign path through the real handleRecord drive loop.
test "processClientFinished: required client auth verifies real client Certificate + CV" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    // Client credentials: the client fixture has clientAuth EKU so the
    // server's leaf EKU/KU enforcement (leaf_usage=.client_auth) accepts it.
    var client_signer = try signature.PrivateKey.fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.setCredentials(&.{clientEcdsaCertDer()}, client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
    try testing.expectEqual(@as(?Certificate.Parsed, null), server.clientCertificate());
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    // The server flight includes a CertificateRequest; the client now has
    // credentials, so its Finished carries Certificate + CertificateVerify.
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };

    // Inspect the client flight: Certificate (non-empty) + CertificateVerify +
    // Finished, in that order. RFC 8446 §4.4.2, §4.4.3, §4.4.4.
    var inspect_rx = try server.rx.clone();
    defer inspect_rx.deinit();
    var inspect_buf: [4096]u8 = undefined;
    @memcpy(inspect_buf[0..client_finished_record.len], client_finished_record);
    const dec = try inspect_rx.decrypt(inspect_buf[0..client_finished_record.len]);
    var hr: HandshakeReader = .init(dec.content);
    const cert_msg = (try hr.next()).?;
    try testing.expectEqual(.certificate, cert_msg.type);
    try testing.expectEqual(.present, try certificate.parseClientCertificate(cert_msg.raw, &.{}));
    const cv_msg = (try hr.next()).?;
    try testing.expectEqual(.certificate_verify, cv_msg.type);
    try testing.expectEqual(.finished, (try hr.next()).?.type);
    try testing.expectEqual(@as(?HandshakeReader.Message, null), try hr.next());

    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expectEqual(.connected, server.state);

    const retained_der = server.clientCertificateDer().?;
    try testing.expectEqualSlices(u8, clientEcdsaCertDer(), retained_der);
    const retained = server.clientCertificate().?;
    const presented: Certificate = .{ .buffer = clientEcdsaCertDer(), .index = 0 };
    const parsed_presented = try presented.parse();
    try testing.expectEqualSlices(u8, parsed_presented.subject(), retained.subject());
    const expected_san = parsed_presented.subject_alt_name_slice;
    const actual_san = retained.subject_alt_name_slice;
    try testing.expectEqualSlices(
        u8,
        parsed_presented.certificate.buffer[expected_san.start..expected_san.end],
        retained.certificate.buffer[actual_san.start..actual_san.end],
    );

    // RFC 8446 §7.1 — the ticket PSK binds the complete client-auth flight,
    // including Certificate, CertificateVerify, and client Finished.
    var ticket_psk = try server.deriveTicketPsk();
    defer ticket_psk.secureZero();
    const ticket_record = try server.sendNewSessionTicket(
        &ticket_psk,
        .{
            .ticket_lifetime = 60,
            .ticket_age_add = 0x12345678,
            .ticket = "client-auth-ticket",
        },
        &server_out,
    );
    var nst_out: [64]u8 = undefined;
    const ticket_event = try client.handleRecord(
        server_out[0..ticket_record.len],
        &nst_out,
    );
    const nst = switch (ticket_event) {
        .new_session_ticket => |ticket| ticket,
        else => return error.UnexpectedEvent,
    };
    var session = try client.deriveSessionTicket(nst);
    defer session.secureZero();
    try testing.expectEqualSlices(
        u8,
        ticket_psk.psk.constSlice(),
        session.psk.constSlice(),
    );
    server.completeWrite();
}

// RFC 8446 §4.4.3, §4.4.4 — a chain-valid client identity is not retained
// unless CertificateVerify and Finished both authenticate the client.
test "processClientFinished: bad client Finished does not retain identity" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_signer = try signature.PrivateKey.fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.setCredentials(&.{clientEcdsaCertDer()}, client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };

    var inspect_rx = try server.rx.clone();
    defer inspect_rx.deinit();
    var inspect_buf: [4096]u8 = undefined;
    @memcpy(inspect_buf[0..client_finished_record.len], client_finished_record);
    const dec = try inspect_rx.decrypt(inspect_buf[0..client_finished_record.len]);
    dec.content[dec.content.len - 1] ^= 0xff;

    var tampered_tx = try server.rx.clone();
    defer tampered_tx.deinit();
    var tampered_wire: [4096]u8 = undefined;
    const tampered_record = try tampered_tx.encrypt(.handshake, dec.content, &tampered_wire);
    client.completeWrite();
    try testing.expectError(
        error.InvalidVerifyData,
        server.processClientFinished(tampered_wire[0..tampered_record.len]),
    );
    try testing.expectEqual(.wait_client_finished, server.state);
    try testing.expectEqual(@as(usize, 0), server.client_cert.len);
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
}

// RFC 8446 §4.4.2, §4.4.3 — omitting caller-owned retention storage does not
// prevent successful client authentication; the verified identity is null.
test "processClientFinished: client identity requires caller-owned storage" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_signer = try signature.PrivateKey.fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.setCredentials(&.{clientEcdsaCertDer()}, client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);

    try testing.expectEqual(.connected, server.state);
    try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
    try testing.expectEqual(@as(?Certificate.Parsed, null), server.clientCertificate());
}

// RFC 8446 §4.4.3 — a client CertificateVerify whose signature does not match
// the leaf certificate public key is rejected (decrypt_error). The client
// presents the fixture cert but signs with a different private key.
test "processClientFinished: required client auth rejects forged CertificateVerify" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    // Present the client fixture cert (clientAuth EKU) but sign with a DISTINCT
    // private key (all-zeros scalar is invalid for P-256; use a deterministic
    // non-fixture scalar).
    const wrong_scalar = @as([32]u8, @splat(0x42));
    var client_signer = try signature.PrivateKey.fromP256Scalar(&wrong_scalar);
    defer client_signer.deinit();
    client.setCredentials(&.{clientEcdsaCertDer()}, client_signer.signer());
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(server_keypair),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    // The server verifies the CertificateVerify against the fixture cert's
    // public key, but the signature was made with a different key.
    try testing.expectError(
        error.SignatureVerificationFailed,
        server.processClientFinished(client_out[0..client_finished_record.len]),
    );
}

// RFC 8446 §4.2.3, §4.4.2.2 — reproduce #209: a server must not send a
// certificate whose signature algorithm is excluded by signature_algorithms_cert.
test "sendPreparedServerFlight: excluded signature_algorithms_cert gets handshake_failure" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    try server.setCredentials(&.{serverEcdsaCertDer()}, signer.signer());
    var sh_out: [256]u8 = undefined;
    _ = try acceptWithSignatureOffersForTest(
        &server,
        &.{.ecdsa_secp256r1_sha256},
        &.{.rsa_pkcs1_sha256},
        &sh_out,
    );

    var flight_rx = try server.tx.clone();
    defer flight_rx.deinit();
    var flight_out: [4096]u8 = undefined;
    const failure: FlightError = if (server.sendPreparedServerFlight(&flight_out)) |record| {
        // On unpatched code, the server ignores signature_algorithms_cert and
        // sends the ECDSA-signed certificate the client declared it cannot verify.
        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(record.?, &flight_rx, &leaf_buf);
        const parsed = try (Certificate{ .buffer = leaf_der, .index = 0 }).parse();
        try testing.expectEqual(
            Certificate.Algorithm.ecdsa_with_SHA256,
            parsed.signature_algorithm,
        );
        return error.UnverifiableCertificateEmitted;
    } else |err| err;
    try testing.expectEqual(error.NoCommonSignatureScheme, failure);
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(failure).?,
    );

    var alert_rx = try server.tx.clone();
    defer alert_rx.deinit();
    var alert_out: [64]u8 = undefined;
    const alert_record = try server.sendAlert(.handshake_failure, &alert_out);
    var alert_wire: [64]u8 = undefined;
    @memcpy(alert_wire[0..alert_record.len], alert_record);
    const dec = try alert_rx.decrypt(alert_wire[0..alert_record.len]);
    const received = try alert.parse(dec.content);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.handshake_failure, received.description);
}

// RFC 8446 §4.2.3, §4.4.2.2 — when signature_algorithms_cert is omitted, the
// server falls back to signature_algorithms for certificate chain selection.
test "sendPreparedServerFlight: omitted signature_algorithms_cert falls back" {
    // Native verifies RSA-PSS but deliberately has no RSA private-key signing.
    if (comptime backend.active == .native) return error.SkipZigTest;
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;
    var signer: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer signer.deinit();

    // rsa_pss_cert_der is signed with sha256WithRSAEncryption (rsa_pkcs1_sha256).
    // Omitting signature_algorithms_cert with only rsa_pss_rsae_sha256 in
    // signature_algorithms satisfies CertificateVerify but excludes the cert.
    var rejected: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer rejected.deinit();
    try rejected.setCredentials(&.{serverRsaPssCertDer()}, signer.signer());
    var sh_out: [256]u8 = undefined;
    _ = try acceptWithSignatureOffersForTest(
        &rejected,
        &.{.rsa_pss_rsae_sha256},
        null,
        &sh_out,
    );

    var flight_rx = try rejected.tx.clone();
    defer flight_rx.deinit();
    var flight_out: [4096]u8 = undefined;
    const failure: FlightError = if (rejected.sendPreparedServerFlight(&flight_out)) |rec| {
        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(rec.?, &flight_rx, &leaf_buf);
        const parsed = try (Certificate{ .buffer = leaf_der, .index = 0 }).parse();
        try testing.expectEqual(
            Certificate.Algorithm.sha256WithRSAEncryption,
            parsed.signature_algorithm,
        );
        return error.UnverifiableCertificateEmitted;
    } else |err| err;
    try testing.expectEqual(error.NoCommonSignatureScheme, failure);
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(failure).?,
    );

    var alert_rx = try rejected.tx.clone();
    defer alert_rx.deinit();
    var alert_out: [64]u8 = undefined;
    const alert_record = try rejected.sendAlert(.handshake_failure, &alert_out);
    var alert_wire: [64]u8 = undefined;
    @memcpy(alert_wire[0..alert_record.len], alert_record);
    const dec = try alert_rx.decrypt(alert_wire[0..alert_record.len]);
    const received = try alert.parse(dec.content);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.handshake_failure, received.description);

    // Adding rsa_pkcs1_sha256 to signature_algorithms with signature_algorithms_cert
    // still omitted allows the fallback path to complete the handshake normally.
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloWithSignatureOffersForTest(
        &ch_buf,
        client_keypair,
        &.{ .rsa_pss_rsae_sha256, .rsa_pkcs1_sha256 },
        null,
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var accepted: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer accepted.deinit();
    try accepted.setCredentials(&.{serverRsaPssCertDer()}, signer.signer());
    const sh_record = try accepted.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );
    const flight_record = (try accepted.sendPreparedServerFlight(&flight_out)).?;

    var client: ClientHandshake = .init(.{
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    client.injectClientHello(ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    var flight_copy: [4096]u8 = undefined;
    @memcpy(flight_copy[0..flight_record.len], flight_record);
    var fin_out: [256]u8 = undefined;
    const ev = try client.handleRecord(flight_copy[0..flight_record.len], &fin_out);
    try testing.expectEqual(.connected, client.state);
    accepted.completeWrite();
    var fin_copy: [256]u8 = undefined;
    @memcpy(fin_copy[0..ev.write.len], ev.write);
    var srv_out: [64]u8 = undefined;
    _ = try accepted.handleRecord(fin_copy[0..ev.write.len], &srv_out);
    try testing.expectEqual(.connected, accepted.state);
}

// RFC 8446 §4.2.3, §4.4.2.2 — a client permitting the chain's algorithm in
// signature_algorithms_cert completes the full handshake normally.
test "sendPreparedServerFlight: permitted signature_algorithms_cert completes handshake" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloWithSignatureOffersForTest(
        &ch_buf,
        client_keypair,
        &.{.ecdsa_secp256r1_sha256},
        &.{.ecdsa_secp256r1_sha256},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    try server.setCredentials(&.{serverEcdsaCertDer()}, signer.signer());
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );
    var flight_out: [4096]u8 = undefined;
    const flight_record = (try server.sendPreparedServerFlight(&flight_out)).?;

    var client: ClientHandshake = .init(.{
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    client.injectClientHello(ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    var flight_copy: [4096]u8 = undefined;
    @memcpy(flight_copy[0..flight_record.len], flight_record);
    var fin_out: [256]u8 = undefined;
    const ev = try client.handleRecord(flight_copy[0..flight_record.len], &fin_out);
    try testing.expectEqual(.connected, client.state);
    server.completeWrite();
    var fin_copy: [256]u8 = undefined;
    @memcpy(fin_copy[0..ev.write.len], ev.write);
    var srv_out: [64]u8 = undefined;
    _ = try server.handleRecord(fin_copy[0..ev.write.len], &srv_out);
    try testing.expectEqual(.connected, server.state);
}

// RFC 8446 §4.2.3, §4.4.2.2 — a server with two chains picks the one the
// client can verify via signature_algorithms_cert, rather than its own
// preference order, even when signature_algorithms allows both signers.
test "sendPreparedServerFlight: two-chain server selects the chain the client can verify" {
    if (comptime backend.active == .native) return error.SkipZigTest;
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;
    var rsa_key: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer rsa_key.deinit();
    var ecdsa_key: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer ecdsa_key.deinit();

    const rsa_cred: Credentials = .{
        .chain = .{ .single = serverRsaPssCertDer() },
        .signer = rsa_key.signer(),
    };
    const ecdsa_cred: Credentials = .{
        .chain = .{ .single = serverEcdsaCertDer() },
        .signer = ecdsa_key.signer(),
    };
    const both_cv = [_]SignatureScheme{ .rsa_pss_rsae_sha256, .ecdsa_secp256r1_sha256 };

    // Case 1: server prefers RSA first, but client's signature_algorithms_cert
    // allows only ECDSA -> server must select the second (ECDSA) chain.
    {
        const candidates = [_]Credentials{ rsa_cred, ecdsa_cred };
        const client_keypair: x25519.KeyPair = .generate();
        var ch_buf: [512]u8 = undefined;
        const ch = try encodeClientHelloWithSignatureOffersForTest(
            &ch_buf,
            client_keypair,
            &both_cv,
            &.{.ecdsa_secp256r1_sha256},
        );
        var ch_record: [1024]u8 = undefined;
        const header: frame.Header = .init(.handshake, @intCast(ch.len));
        header.write(ch_record[0..frame.header_len]);
        @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

        var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
        defer server.deinit();
        try server.setCredentialCandidates(&candidates);
        var sh_out: [256]u8 = undefined;
        const sh_record = try server.acceptClientHello(
            ch_record[0 .. frame.header_len + ch.len],
            &sh_out,
        );
        var flight_rx = try server.tx.clone();
        defer flight_rx.deinit();
        var flight_out: [4096]u8 = undefined;
        const flight_record = (try server.sendPreparedServerFlight(&flight_out)).?;

        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(flight_record, &flight_rx, &leaf_buf);
        try testing.expectEqualSlices(u8, serverEcdsaCertDer(), leaf_der);

        var client: ClientHandshake = .init(.{
            .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
            .host_name = "ztls.server.test",
            .now_sec = 0,
            .random = .zero,
            .insecure_no_chain_anchor = true,
        });
        defer client.deinit();
        client.injectClientHello(ch);
        try client.processServerHello(sh_record[frame.header_len..]);
        var flight_copy: [4096]u8 = undefined;
        @memcpy(flight_copy[0..flight_record.len], flight_record);
        var fin_out: [256]u8 = undefined;
        _ = try client.handleRecord(flight_copy[0..flight_record.len], &fin_out);
        try testing.expectEqual(.connected, client.state);
    }

    // Case 2: server prefers ECDSA first, but client's signature_algorithms_cert
    // allows only rsa_pkcs1_sha256 -> server must select the second (RSA) chain.
    {
        const candidates = [_]Credentials{ ecdsa_cred, rsa_cred };
        const client_keypair: x25519.KeyPair = .generate();
        var ch_buf: [512]u8 = undefined;
        const ch = try encodeClientHelloWithSignatureOffersForTest(
            &ch_buf,
            client_keypair,
            &both_cv,
            &.{.rsa_pkcs1_sha256},
        );
        var ch_record: [1024]u8 = undefined;
        const header: frame.Header = .init(.handshake, @intCast(ch.len));
        header.write(ch_record[0..frame.header_len]);
        @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

        var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
        defer server.deinit();
        try server.setCredentialCandidates(&candidates);
        var sh_out: [256]u8 = undefined;
        const sh_record = try server.acceptClientHello(
            ch_record[0 .. frame.header_len + ch.len],
            &sh_out,
        );
        var flight_rx = try server.tx.clone();
        defer flight_rx.deinit();
        var flight_out: [4096]u8 = undefined;
        const flight_record = (try server.sendPreparedServerFlight(&flight_out)).?;

        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(flight_record, &flight_rx, &leaf_buf);
        try testing.expectEqualSlices(u8, serverRsaPssCertDer(), leaf_der);

        var client: ClientHandshake = .init(.{
            .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .insecure_no_chain_anchor = true,
        });
        defer client.deinit();
        client.injectClientHello(ch);
        try client.processServerHello(sh_record[frame.header_len..]);
        var flight_copy: [4096]u8 = undefined;
        @memcpy(flight_copy[0..flight_record.len], flight_record);
        var fin_out: [256]u8 = undefined;
        _ = try client.handleRecord(flight_copy[0..flight_record.len], &fin_out);
        try testing.expectEqual(.connected, client.state);
    }

    // Case 3: neither chain matches signature_algorithms_cert -> handshake_failure.
    {
        const candidates = [_]Credentials{ rsa_cred, ecdsa_cred };
        var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
        defer server.deinit();
        try server.setCredentialCandidates(&candidates);
        var sh_out: [256]u8 = undefined;
        _ = try acceptWithSignatureOffersForTest(&server, &both_cv, &.{.ed25519}, &sh_out);
        var flight_out: [4096]u8 = undefined;
        try testing.expectError(
            error.NoCommonSignatureScheme,
            server.sendPreparedServerFlight(&flight_out),
        );
    }
}

// RFC 8446 §4.2.3, §4.4.2.2 — a server certificate signed with RSASSA-PSS
// (SHA-256) matches a client offering rsa_pss_rsae_sha256 in
// signature_algorithms_cert or fallback signature_algorithms, and is rejected
// when excluded.
test "sendPreparedServerFlight: RSASSA-PSS signed certificate matches rsa_pss_rsae_sha256" {
    if (comptime backend.active == .native) return error.SkipZigTest;
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;
    var signer: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer signer.deinit();

    // Explicit signature_algorithms_cert=[rsa_pss_rsae_sha256] accepts the
    // RSASSA-PSS-signed certificate and emits it in the server flight.
    {
        var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
        defer server.deinit();
        try server.setCredentials(&.{serverRsaPssSignedCertDer()}, signer.signer());
        var sh_out: [256]u8 = undefined;
        _ = try acceptWithSignatureOffersForTest(
            &server,
            &.{.rsa_pss_rsae_sha256},
            &.{.rsa_pss_rsae_sha256},
            &sh_out,
        );
        var flight_rx = try server.tx.clone();
        defer flight_rx.deinit();
        var flight_out: [4096]u8 = undefined;
        const flight_record = (try server.sendPreparedServerFlight(&flight_out)).?;
        var leaf_buf: [2048]u8 = undefined;
        const leaf_der = try leafCertificateFromFlightForTest(flight_record, &flight_rx, &leaf_buf);
        try testing.expectEqualSlices(u8, serverRsaPssSignedCertDer(), leaf_der);
    }

    // Omitted signature_algorithms_cert falls back to signature_algorithms,
    // which includes rsa_pss_rsae_sha256 -> succeeds.
    {
        var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
        defer server.deinit();
        try server.setCredentials(&.{serverRsaPssSignedCertDer()}, signer.signer());
        var sh_out: [256]u8 = undefined;
        _ = try acceptWithSignatureOffersForTest(
            &server,
            &.{.rsa_pss_rsae_sha256},
            null,
            &sh_out,
        );
        var flight_out: [4096]u8 = undefined;
        try testing.expect((try server.sendPreparedServerFlight(&flight_out)) != null);
    }

    // Excluding rsa_pss_rsae_sha256 from signature_algorithms_cert rejects the
    // RSASSA-PSS-signed certificate with NoCommonSignatureScheme.
    {
        var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
        defer server.deinit();
        try server.setCredentials(&.{serverRsaPssSignedCertDer()}, signer.signer());
        var sh_out: [256]u8 = undefined;
        _ = try acceptWithSignatureOffersForTest(
            &server,
            &.{.rsa_pss_rsae_sha256},
            &.{.ecdsa_secp256r1_sha256},
            &sh_out,
        );
        var flight_out: [4096]u8 = undefined;
        try testing.expectError(
            error.NoCommonSignatureScheme,
            server.sendPreparedServerFlight(&flight_out),
        );
    }
}

// RFC 8446 §4.2.3, §4.4.2.2, §4.4.3 — the default ClientHello offers the
// RSASSA-PSS certificate schemes, and a client completes a handshake with a
// server whose certificate is signed with RSASSA-PSS.
test "client accepts an RSASSA-PSS-signed server certificate by default" {
    // Native verifies RSA-PSS but deliberately has no RSA private-key signing.
    if (comptime backend.active == .native) return error.SkipZigTest;
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;

    var signer: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer signer.deinit();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 1_800_000_000,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    var client_out: [1024]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    try server.setCredentials(&.{serverRsaPssSignedCertDer()}, signer.signer());
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    server.completeWrite();
    try client.processServerHello(sh_record[frame.header_len..]);

    const flight_record = (try server.sendPreparedServerFlight(&server_out)).?;
    const event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
}

// RFC 8446 §4.2.3, §4.4.2.2 — a client that excludes PSS certificate schemes
// rejects a PSS-signed certificate even if a peer sends it anyway.
test "client rejects an excluded RSASSA-PSS-signed server certificate" {
    if (comptime backend.active == .native) return error.SkipZigTest;
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;

    var signer: signature.PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, serverRsaPssKeyPem());
    defer signer.deinit();
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloWithSignatureOffersForTest(
        &ch_buf,
        client_keypair,
        &.{.rsa_pss_rsae_sha256},
        &.{.ecdsa_secp256r1_sha256},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    try server.setCredentials(&.{serverRsaPssSignedCertDer()}, signer.signer());
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &server_out,
    );
    server.completeWrite();

    var client: ClientHandshake = .init(.{
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = null,
        .now_sec = 1_800_000_000,
        .random = .zero,
        .insecure_no_chain_anchor = true,
    });
    defer client.deinit();
    client.injectClientHello(ch);
    try client.processServerHello(sh_record[frame.header_len..]);

    // Fault injection: emit a chain that the client explicitly excluded. The
    // server's own selection check is tested separately; this isolates the
    // client's certificate policy from that server-side refusal.
    server.offered_cert_signature_schemes.insert(.rsa_pss_rsae_sha256);
    const flight_record = (try server.sendPreparedServerFlight(&server_out)).?;
    var client_out: [1024]u8 = undefined;
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        client.handleRecord(server_out[0..flight_record.len], &client_out),
    );
}

// Configuration-time validation: unreadable or empty certificate chains fail
// when credentials are configured instead of surfacing as per-handshake
// handshake_failure alerts.
test "setCredentials: unreadable or empty chain fails at configuration time" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();

    try testing.expectError(
        error.EmptyCertificateChain,
        server.setCredentials(&.{}, signer.signer()),
    );
    try testing.expectError(
        error.InvalidCertificate,
        server.setCredentials(&.{"not-a-der-cert"}, signer.signer()),
    );
    try testing.expectError(
        error.EmptyCertificateChain,
        server.setCredentialCandidates(&.{}),
    );
    try testing.expectError(
        error.InvalidCertificate,
        server.setCredentialCandidates(&.{
            .{ .chain = .{ .single = serverEcdsaCertDer() }, .signer = signer.signer() },
            .{ .chain = .{ .single = "not-a-der-cert" }, .signer = signer.signer() },
        }),
    );
}

// RFC 8446 §4.4.3 — reproduce #208: an ECDSA credential must not answer an
// RSA-PSS-only offer with an ECDSA CertificateVerify.
test "sendPreparedServerFlight: RSA-only offer gets handshake_failure" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    try server.setCredentials(&.{serverEcdsaCertDer()}, signer.signer());
    var sh_out: [256]u8 = undefined;
    const accepted = acceptWithSignatureSchemesForTest(
        &server,
        &.{.rsa_pss_rsae_sha256},
        &sh_out,
    );

    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256)) {
        try testing.expectError(error.NoCommonSignatureScheme, accepted);
        try testing.expectEqual(
            alert.Description.handshake_failure,
            alert.alertForError(error.NoCommonSignatureScheme).?,
        );
        var alert_out: [64]u8 = undefined;
        const alert_record = try server.sendAlert(.handshake_failure, &alert_out);
        const received = try alert.parse(alert_record[frame.header_len..]);
        try testing.expectEqual(.fatal, received.level);
        try testing.expectEqual(.handshake_failure, received.description);
        return;
    }
    _ = try accepted;

    var flight_rx = try server.tx.clone();
    defer flight_rx.deinit();
    var flight_out: [4096]u8 = undefined;
    const failure: FlightError = if (server.sendPreparedServerFlight(&flight_out)) |record| {
        // The original #208 path reached this assertion with an ECDSA
        // CertificateVerify for the RSA-PSS-only offer.
        try testing.expectEqual(
            SignatureScheme.ecdsa_secp256r1_sha256,
            try certificateVerifySchemeForTest(record.?, &flight_rx),
        );
        return error.UnofferedCertificateVerifyEmitted;
    } else |err| err;
    try testing.expectEqual(error.NoCommonSignatureScheme, failure);
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(failure).?,
    );

    var alert_rx = try server.tx.clone();
    defer alert_rx.deinit();
    var alert_out: [64]u8 = undefined;
    const alert_record = try server.sendAlert(.handshake_failure, &alert_out);
    var alert_wire: [64]u8 = undefined;
    @memcpy(alert_wire[0..alert_record.len], alert_record);
    const dec = try alert_rx.decrypt(alert_wire[0..alert_record.len]);
    const received = try alert.parse(dec.content);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.handshake_failure, received.description);
}

// RFC 8446 §4.4.3 — the server selects the credential's scheme from the
// client's offer, including when an unusable scheme appears first.
test "sendAuthenticatedFlight: mixed signature offer selects the credential scheme" {
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try acceptWithSignatureSchemesForTest(
        &server,
        &.{ .rsa_pss_rsae_sha256, .ecdsa_secp256r1_sha256 },
        &sh_out,
    );

    var flight_rx = try server.tx.clone();
    defer flight_rx.deinit();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &flight_out,
    );
    try testing.expectEqual(
        SignatureScheme.ecdsa_secp256r1_sha256,
        try certificateVerifySchemeForTest(flight_record, &flight_rx),
    );
}

// RFC 8446 §4.2.3 — an explicit RSA-PSS-SHA512 credential remains valid when
// the client offers it beside a backend-advertised ECDSA scheme.
test "sendAuthenticatedFlight: offered RSA-PSS-SHA512 matches its credential" {
    if (comptime backend.active == .native) return error.SkipZigTest;
    var signer: signature.PrivateKey = try .fromPem(
        .rsa_pss_rsae_sha512,
        serverRsaPssKeyPem(),
    );
    defer signer.deinit();
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try acceptWithSignatureSchemesForTest(
        &server,
        &.{ .ecdsa_secp256r1_sha256, .rsa_pss_rsae_sha512 },
        &sh_out,
    );

    var flight_rx = try server.tx.clone();
    defer flight_rx.deinit();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverRsaPssCertDer()},
        signer.signer(),
        &plaintext,
        &flight_out,
    );
    try testing.expectEqual(
        SignatureScheme.rsa_pss_rsae_sha512,
        try certificateVerifySchemeForTest(flight_record, &flight_rx),
    );
}

test "sendAuthenticatedFlight: client processes CertificateVerify and Finished" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "ztls.server.test",
        &.{"h2"},
    );
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    server.supportAlpn(&.{"h2"});
    var sh_out: [256]u8 = undefined;
    const sh_record = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &sh_out,
    );

    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();
    var plaintext: [4096]u8 = undefined;
    var flight_out: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer_api,
        &plaintext,
        &flight_out,
    );

    var client: ClientHandshake = .init(.{
        .keypairs = .initWithP256(client_keypair, try testP256KeyPair()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.offerAlpn(&.{"h2"});
    client.policy.insecure_no_chain_anchor = true;
    client.injectClientHello(ch);
    try client.processServerHello(sh_record[frame.header_len..]);
    const dec = try client.rx.decrypt(flight_out[0..flight_record.len]);
    try client.processFlight(dec.content, client.policy);
    try testing.expectEqual(.send_finished, client.state);
    try testing.expectEqualStrings("h2", client.selectedAlpnProtocol().?);
}

test "processClientFinished: verifies Finished and installs app keys" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &s.client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, fin, &fin_wire);
    try server.processClientFinished(fin_wire[0..fin_record.len]);
    try testing.expectEqual(.connected, server.state);
    try testing.expectEqual(@as(u64, 0), server.rx.seq);
    try testing.expectEqual(@as(u64, 0), server.tx.seq);
}

fn advanceToClientFinishedForTest(server: *ServerHandshake) !void {
    const keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var out: [512]u8 = undefined;
    _ = try server.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    _ = try server.sendAnonymousFlightForTest(&out);
}

// RFC 8446 §4.4.4 and §6.2 — Finished is last, with no substitute message.
test "public Finished paths reject trailing and non-Finished handshake messages" {
    const placements: []const enum { trailing, replacement } = &.{ .trailing, .replacement };
    const entries: []const enum { direct, record } = &.{ .direct, .record };
    for (placements) |placement| {
        for (entries) |entry| {
            var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
            defer server.deinit();
            try advanceToClientFinishedForTest(&server);
            var plain: [64]u8 = undefined;
            const fin = switch (server.suite_state) {
                inline .sha256, .sha384 => |*s| blk: {
                    const th = s.transcript.peek();
                    break :blk try finished.encode(
                        @TypeOf(s.transcript),
                        &plain,
                        &s.client_finished_key.data,
                        &th,
                    );
                },
                else => unreachable,
            };
            const offset: usize = switch (placement) {
                .trailing => fin.len,
                .replacement => 0,
            };
            // A complete KeyUpdate is illegal in either position.
            const update = [_]u8{ @backingInt(HandshakeType.key_update), 0, 0, 1, 0 };
            @memcpy(plain[offset..][0..update.len], &update);
            var client_tx = try server.rx.clone();
            defer client_tx.deinit();
            var wire_record: [128]u8 = undefined;
            const record = try client_tx.encrypt(
                .handshake,
                plain[0 .. offset + update.len],
                &wire_record,
            );
            var out: [128]u8 = undefined;
            const result: HandleError!void = switch (entry) {
                .direct => server.processClientFinished(wire_record[0..record.len]),
                .record => blk: {
                    _ = server.handleRecord(
                        wire_record[0..record.len],
                        &out,
                    ) catch |err| break :blk err;
                    break :blk {};
                },
            };
            const failure: HandleError = if (result) |_| {
                return error.TestExpectedError;
            } else |err| err;
            try testing.expectEqual(error.UnexpectedMessage, failure);
            try testing.expectEqual(.wait_client_finished, server.state);
            var peer = try server.tx.clone();
            defer peer.deinit();
            const response = try server.sendAlert(alert.alertForError(failure).?, &out);
            const decoded = try peer.decrypt(out[0..response.len]);
            try testing.expectEqual(.alert, decoded.content_type);
            const received = try alert.parse(decoded.content);
            try testing.expectEqual(.fatal, received.level);
            try testing.expectEqual(.unexpected_message, received.description);
        }
    }
}

// RFC 7301 §3.2 — disjoint ALPN lists require no_application_protocol.
test "handleRecord: rejects disjoint ALPN offers with the required alert" {
    const keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, keypair.public_key, null, &.{"h2"});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    server.supportAlpn(&.{"http/1.1"});
    var out: [512]u8 = undefined;
    const result = server.handleRecord(record[0 .. frame.header_len + ch.len], &out);
    const failure: HandleError = if (result) |_| return error.TestExpectedError else |err| err;
    try testing.expectEqual(error.NoApplicationProtocol, failure);
    try testing.expectEqual(.wait_ch, server.state);
    const response = try server.sendAlert(alert.alertForError(failure).?, &out);
    const alert_header = try frame.parseHeader(response);
    try testing.expectEqual(.alert, alert_header.content_type);
    const received = try alert.parse(response[frame.header_len..]);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.no_application_protocol, received.description);
}

// RFC 8446 §4.4.2.2 — an unsupported client key fails before CertificateVerify.
test "processClientFinished: rejects a client key above retention capacity" {
    // ziglint-ignore: Z007 -- Fixture imports stay test-local for published packages (#66).
    const fixtures = @import("fixtures");
    var bundle: std.crypto.Certificate.Bundle = .{ .map = .empty, .bytes = .empty };
    defer bundle.deinit(testing.allocator);
    try bundle.bytes.appendSlice(testing.allocator, &fixtures.key_capacity_root_der);
    try bundle.parseCert(testing.allocator, 0, fixtures.key_capacity_time);
    const config: Config = try testConfig(.generate());
    const server_config: ServerConfig = .{
        .client_auth = .required,
        .client_auth_bundle = &bundle,
        .client_auth_now_sec = fixtures.key_capacity_time,
    };
    var server: ServerHandshake = .init(server_config, config);
    defer server.deinit();
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);
    var out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &out);
    var signer: signature.PrivateKey = try .fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plain: [4096]u8 = undefined;
    _ = try server.sendAuthenticatedFlight(&.{serverEcdsaCertDer()}, signer.signer(), &plain, &out);
    const cert = try certificate.encode(&plain, &.{}, &.{
        &fixtures.key_capacity_leaf_der,
        &fixtures.key_capacity_root_der,
    });
    const verified = try certificate.parseClientChain(cert, &.{}, server.client_cert_policy);
    try testing.expect(verified.pub_key.len > max_client_leaf_pub_key);
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    const record = try client_tx.encrypt(.handshake, cert, &out);
    const result = server.processClientFinished(out[0..record.len]);
    const failure: ClientFinishedError = if (result) |_| {
        return error.TestExpectedError;
    } else |err| err;
    try testing.expectEqual(error.CertificateKeyTooLarge, failure);
    var peer = try server.tx.clone();
    defer peer.deinit();
    const response = try server.sendAlert(alert.alertForError(failure).?, &out);
    const decoded = try peer.decrypt(out[0..response.len]);
    try testing.expectEqual(.alert, decoded.content_type);
    const received = try alert.parse(decoded.content);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.unsupported_certificate, received.description);
}

// RFC 8446 §4.4.4 — the server must reject a client Finished with a bad
// verify_data MAC. Regression for the NEGATIVE_SPACE gap: bad-ClientFinished
// negative tests were partial.
test "processClientFinished: rejects bad verify_data" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &s.client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };
    // Tamper one byte of the verify_data (after the 4-byte handshake header).
    var tampered: [64]u8 = undefined;
    @memcpy(tampered[0..fin.len], fin);
    tampered[5] ^= 0xff;

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var fin_wire: [128]u8 = undefined;
    const fin_record = try client_tx.encrypt(.handshake, tampered[0..fin.len], &fin_wire);
    try testing.expectError(
        error.InvalidVerifyData,
        server.processClientFinished(fin_wire[0..fin_record.len]),
    );
    try testing.expectEqual(.wait_client_finished, server.state);
}

// RFC 8446 §4.5 — if the server declined 0-RTT (or no 0-RTT was offered),
// the client MUST NOT send EndOfEarlyData. The server must reject an
// unexpected EOED. Regression for the H5b Q3 coverage gap: the server's
// flight-walk rejects any non-Finished handshake type when no client auth is
// configured.
test "processClientFinished: rejects EndOfEarlyData when 0-RTT was not accepted" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);
    try testing.expect(server.early_rx == null);

    // Craft an EndOfEarlyData handshake message (type 0x05, 3-byte zero length).
    const eoed = [_]u8{ 0x05, 0x00, 0x00, 0x00 };
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var eoed_wire: [128]u8 = undefined;
    const eoed_record = try client_tx.encrypt(.handshake, &eoed, &eoed_wire);
    try testing.expectError(
        error.UnexpectedMessage,
        server.processClientFinished(eoed_wire[0..eoed_record.len]),
    );
    try testing.expectEqual(.wait_client_finished, server.state);
}

// RFC 8446 §4.1.2 — TLS 1.3 has no renegotiation; a second ClientHello is an
// unexpected_message after the first ClientHello.
test "handleRecord: rejects second plaintext ClientHello before Finished" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(ch_record[0 .. frame.header_len + ch.len], &sh_out),
    );

    var peer = try server.tx.clone();
    defer peer.deinit();
    const rec = try server.sendAlert(.unexpected_message, &sh_out);
    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(.alert, dec.content_type);
    const a = try alert.parse(dec.content);
    try testing.expectEqual(.unexpected_message, a.description);
}

// RFC 8446 §4.1.2 — a protected ClientHello after connection establishment is
// still renegotiation and must be rejected.
test "handleRecord: rejects protected ClientHello after connected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const client_hello_type = @backingInt(HandshakeType.client_hello);
    const renegotiate = [_]u8{ client_hello_type, 0x00, 0x00, 0x00 };
    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, &renegotiate, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );

    var peer = try server.tx.clone();
    defer peer.deinit();
    const rec = try server.sendAlert(.unexpected_message, &out);
    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(.alert, dec.content_type);
    const a = try alert.parse(dec.content);
    try testing.expectEqual(.unexpected_message, a.description);
}

// RFC 8446 §4.6.3 — KeyUpdate is post-handshake only.
test "handleRecord: rejects client KeyUpdate before Finished" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
    try testing.expectEqual(.wait_client_finished, server.state);
}

// RFC 8446 §4.6.3, §5.2 — RX state is independent from an outstanding TX
// record; a KeyUpdate request ratchets RX without changing TX.
test "receiveRecord: RX progresses while a server TX record is pending" {
    var server = try connectedTestServer();
    defer server.deinit();

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    var server_out: [64]u8 = undefined;
    _ = try server.sendApplicationData("blocked", &server_out);
    const tx_before = server.txKtlsInfo();

    var peer_out: [128]u8 = undefined;
    const app = try client_tx.encrypt(.application_data, "ping", &peer_out);
    var app_record: [64]u8 = undefined;
    @memcpy(app_record[0..app.len], app);
    const app_event = try server.receiveRecord(app_record[0..app.len]);
    try testing.expectEqualSlices(u8, "ping", app_event.application_data);

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const update = try client_tx.encrypt(.handshake, &ku, &peer_out);
    var update_record: [64]u8 = undefined;
    @memcpy(update_record[0..update.len], update);
    const update_event = try server.receiveRecord(update_record[0..update.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, update_event.key_update);
    try testing.expectEqual(tx_before, server.txKtlsInfo());

    try testing.expectError(
        error.PendingWrite,
        server.handleRecord(update_record[0..update.len], &server_out),
    );
}

// RFC 8446 §4.6.3, §5.3 — Linux kTLS supplies one decrypted record and owns
// its sequence number. The server still validates KeyUpdate and ratchets RX.
test "receiveKtlsRecord: server processes kernel-decrypted records" {
    var server = try connectedTestServer();
    defer server.deinit();

    const rx_before = server.rxKtlsInfo();
    const tx_before = server.txKtlsInfo();
    var app = "ping".*;
    const app_event = try server.receiveKtlsRecord(.application_data, &app);
    try testing.expectEqualSlices(u8, "ping", app_event.application_data);
    try testing.expectEqual(rx_before, server.rxKtlsInfo());

    var update = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const update_event = try server.receiveKtlsRecord(.handshake, &update);
    try testing.expectEqual(KeyUpdateRequest.update_requested, update_event.key_update);
    try testing.expectEqual(tx_before, server.txKtlsInfo());
    const rx_after = server.rxKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        rx_before.key[0..rx_before.key_len],
        rx_after.key[0..rx_after.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_after.rec_seq);
    try testing.expect(server.hasPendingKeyUpdateResponse());
    var blocked_out: [max_out_len]u8 = undefined;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        server.sendPreparedApplicationData("blocked".len, &blocked_out),
    );
    try server.ratchetKtlsTx(.update_not_requested);
    try testing.expect(!server.hasPendingKeyUpdateResponse());
}

// RFC 8446 §4.6.3 — an external record layer sends KeyUpdate under the old TX
// key, then asks the engine to derive the next epoch before later records.
test "ratchetKtlsTx: server advances only an idle TX epoch" {
    var server = try connectedTestServer();
    defer server.deinit();

    const tx_before = server.txKtlsInfo();
    const rx_before = server.rxKtlsInfo();
    try server.ratchetKtlsTx(.update_requested);
    const tx_after = server.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_before.key[0..tx_before.key_len],
        tx_after.key[0..tx_after.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &tx_after.rec_seq);
    try testing.expectEqual(rx_before, server.rxKtlsInfo());

    try testing.expect(!server.hasPendingWrite());
    var out: [64]u8 = undefined;
    _ = try server.sendApplicationData("pending", &out);
    try testing.expect(server.hasPendingWrite());
    try testing.expectError(error.PendingWrite, server.ratchetKtlsTx(.update_not_requested));
    server.completeWrite();
    try testing.expect(!server.hasPendingWrite());
}

// RFC 8446 §4.6.3 — a client KeyUpdate(update_requested) ratchets the
// server receive key and elicits a server KeyUpdate(update_not_requested),
// encrypted under the old send key. The event surfaces as `.key_update`
// carrying both epoch changes and the response record.
test "handleRecord: client KeyUpdate(update_requested) ratchets rx and responds" {
    var server = try connectedTestServer();
    defer server.deinit();
    const rx_ktls_0 = server.rxKtlsInfo();
    const tx_ktls_0 = server.txKtlsInfo();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var server_tx_old = try server.tx.clone();
    defer server_tx_old.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    var out: [64]u8 = undefined;
    const ev = try server.handleRecord(rx_buf[0..ku_wire.len], &out);

    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(true, ev.key_update.tx);
    const resp = ev.key_update.response.?;
    var resp_buf: [64]u8 = undefined;
    @memcpy(resp_buf[0..resp.len], resp);
    const dec = try server_tx_old.decrypt(resp_buf[0..resp.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    }, dec.content);
    server.completeWrite();
    const rx_ktls_1 = server.rxKtlsInfo();
    const tx_ktls_1 = server.txKtlsInfo();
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

    var client_tx_1 = try server.rx.clone();
    defer client_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try client_tx_1.encrypt(.application_data, "after", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev_after = try server.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "after", ev_after.application_data);
}

// RFC 8446 §4.6.3 — update_not_requested only ratchets the receive key.
// The event surfaces as `.key_update` with rx=true, tx=false, response=null.
test "handleRecord: client KeyUpdate(update_not_requested) ratchets rx only" {
    var server = try connectedTestServer();
    defer server.deinit();
    const rx_ktls_0 = server.rxKtlsInfo();
    const tx_ktls_0 = server.txKtlsInfo();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    var out: [64]u8 = undefined;
    const ev = try server.handleRecord(rx_buf[0..ku_wire.len], &out);

    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(false, ev.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);

    // RX material changed; TX material unchanged.
    const rx_ktls_1 = server.rxKtlsInfo();
    const tx_ktls_1 = server.txKtlsInfo();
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

    var client_tx_1 = try server.rx.clone();
    defer client_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try client_tx_1.encrypt(.application_data, "after", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev_after2 = try server.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "after", ev_after2.application_data);
}

// RFC 8446 §4.6.3 — server KeyUpdate is encrypted under the old send key, then ratchets.
test "sendKeyUpdate: server-initiated KeyUpdate encrypts under old key then ratchets tx" {
    var server = try connectedTestServer();
    defer server.deinit();
    const tx_ktls_0 = server.txKtlsInfo();
    var peer_rx_old = try server.tx.clone();
    defer peer_rx_old.deinit();
    var out: [64]u8 = undefined;
    const rec = try server.sendKeyUpdate(&out, .update_requested);
    var rec_buf: [64]u8 = undefined;
    @memcpy(rec_buf[0..rec.len], rec);
    const dec = try peer_rx_old.decrypt(rec_buf[0..rec.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    try testing.expectEqualSlices(u8, &.{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    }, dec.content);
    const tx_ktls_1 = server.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &tx_ktls_1.rec_seq);
    try testing.expectError(error.PendingWrite, server.sendKeyUpdate(&out, .update_requested));
    server.completeWrite();
}

// RFC 8446 §4.6.3, §7.2 — after a self-initiated sendKeyUpdate(.update_requested),
// TX ratchets inside that call. When the peer's response KeyUpdate(update_not_requested)
// arrives, the event surfaces rx=true, tx=false, response=null.
test "handleRecord: self-initiated sendKeyUpdate response surfaces rx only" {
    var server = try connectedTestServer();
    defer server.deinit();
    const tx_ktls_0 = server.txKtlsInfo();

    // Self-initiated KeyUpdate: TX ratchets inside the call.
    var out: [64]u8 = undefined;
    _ = try server.sendKeyUpdate(&out, .update_requested);
    server.completeWrite();
    const tx_ktls_1 = server.txKtlsInfo();
    try testing.expect(!mem.eql(
        u8,
        tx_ktls_0.key[0..tx_ktls_0.key_len],
        tx_ktls_1.key[0..tx_ktls_1.key_len],
    ));

    // Peer responds with KeyUpdate(update_not_requested) under the peer's
    // next TX key (which mirrors our next RX key). Build a mirror of our
    // pre-ratchet RX, then ratchet it to produce the peer's response.
    var peer_tx = try server.rx.clone();
    defer peer_tx.deinit();
    const ku_nr = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };
    var ku_buf: [64]u8 = undefined;
    const ku_wire = try peer_tx.encrypt(.handshake, &ku_nr, &ku_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);

    const ev = try server.handleRecord(rx_buf[0..ku_wire.len], &out);
    try testing.expect(ev == .key_update);
    try testing.expectEqual(true, ev.key_update.rx);
    try testing.expectEqual(false, ev.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);

    // RX material changed again (second ratchet).
    const rx_ktls_1 = server.rxKtlsInfo();
    try testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &rx_ktls_1.rec_seq);
}

// RFC 8446 §5.1 — a KeyUpdate must align with a record boundary.
test "handleRecord: KeyUpdate not at record boundary is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    const ku_t = @backingInt(HandshakeType.key_update);
    const ku_nr = @backingInt(KeyUpdateRequest.update_not_requested);
    const two = [_]u8{
        ku_t, 0x00, 0x00, 0x01, ku_nr,
        ku_t, 0x00, 0x00, 0x01, ku_nr,
    };
    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, &two, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §4.6.3 — KeyUpdateRequest only defines values 0 and 1.
test "handleRecord: invalid client KeyUpdate request is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const invalid_ku = [_]u8{ @backingInt(HandshakeType.key_update), 0x00, 0x00, 0x01, 0x02 };
    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, &invalid_ku, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.IllegalParameter,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §5.1 — an encrypted handshake record still must contain a handshake message.
test "handleRecord: zero-length encrypted handshake is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.handshake, "", &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §5.4 — all-zero TLSInnerPlaintext has no content type and maps to
// unexpected_message.
test "handleRecord: all-zero inner plaintext maps to unexpected_message" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    var wire_buf: [64]u8 = undefined;
    const wire_rec = try encryptAllZeroInnerForTest(&client_tx, 3, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );

    var peer = try server.tx.clone();
    defer peer.deinit();
    const alert_record = try server.sendAlert(.unexpected_message, &out);
    var alert_buf: [64]u8 = undefined;
    @memcpy(alert_buf[0..alert_record.len], alert_record);
    const dec = try peer.decrypt(alert_buf[0..alert_record.len]);
    try testing.expectEqual(.alert, dec.content_type);
    const a = try alert.parse(dec.content);
    try testing.expectEqual(.unexpected_message, a.description);
}

// RFC 8446 §5.2, Appendix A — connected endpoints accept application data,
// KeyUpdate, and alerts; other protected content types are unexpected records.
test "handleRecord: illegal post-handshake inner content type is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    var wire_buf: [64]u8 = undefined;
    const wire_rec = try client_tx.encrypt(.change_cipher_spec, "", &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..wire_rec.len], wire_rec);
    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedRecord,
        server.handleRecord(rx_buf[0..wire_rec.len], &out),
    );
}

// RFC 8446 §5.1 — empty application-data records must not reset the
// KeyUpdate flood counter; otherwise an attacker can interleave empty
// records to bypass the cap.
test "handleRecord: empty application data does not reset post-handshake flood counter" {
    var server = try connectedTestServer();
    defer server.deinit();
    server.post_handshake_count = 7;

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var rec_buf: [64]u8 = undefined;
    const app_record = try client_tx.encrypt(.application_data, "", &rec_buf);

    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..app_record.len], app_record);
    var out: [64]u8 = undefined;
    const ev = try server.handleRecord(rx_buf[0..app_record.len], &out);
    try testing.expectEqualSlices(u8, "", ev.application_data);
    try testing.expectEqual(@as(u8, 7), server.post_handshake_count);
}

// RFC 8446 §4.6.3 — the KeyUpdate flood cap fires after more than
// max_post_handshake_messages consecutive post-handshake messages.
test "handleRecord: KeyUpdate flood is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var out: [64]u8 = undefined;

    const H = hkdf.HkdfSha256;
    var client_secret: H.TrafficSecret = switch (server.suite_state) {
        .sha256 => |s| s.client_app_secret,
        .sha384 => unreachable,
        else => unreachable,
    };

    var i: usize = 0;
    const result = while (i < max_post_handshake_messages + 1) : (i += 1) {
        var client_tx = try H.makeRecordLayer(.aes_128_gcm_sha256, client_secret);
        defer client_tx.deinit();
        const ku = [_]u8{
            @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
            @backingInt(KeyUpdateRequest.update_not_requested),
        };
        var ku_buf: [64]u8 = undefined;
        const ku_wire = try client_tx.encrypt(.handshake, &ku, &ku_buf);
        var rx_buf: [64]u8 = undefined;
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);
        client_secret = H.nextTrafficSecret(client_secret);
        _ = server.handleRecord(rx_buf[0..ku_wire.len], &out) catch |e| break e;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);
}

// RFC 8446 §4.6.3, §5.1 — the KeyUpdate flood cap must fire even when
// empty application-data records are interleaved between KeyUpdates.
test "handleRecord: KeyUpdate flood cap fires despite empty app-data interleaving" {
    var server = try connectedTestServer();
    defer server.deinit();
    var out: [64]u8 = undefined;

    var peer_tx = try server.rx.clone();
    defer peer_tx.deinit();

    var i: usize = 0;
    const result = while (i < max_post_handshake_messages + 1) : (i += 1) {
        const ku = [_]u8{
            @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
            @backingInt(KeyUpdateRequest.update_not_requested),
        };
        var ku_buf: [64]u8 = undefined;
        const ku_wire = try peer_tx.encrypt(.handshake, &ku, &ku_buf);
        var rx_buf: [64]u8 = undefined;
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);

        _ = server.handleRecord(rx_buf[0..ku_wire.len], &out) catch |e| break e;

        const next_peer_tx: RecordLayer = try server.rx.clone();
        peer_tx.deinit();
        peer_tx = next_peer_tx;
        var app_buf: [32]u8 = undefined;
        const app_wire = try peer_tx.encrypt(.application_data, "", &app_buf);
        @memcpy(rx_buf[0..app_wire.len], app_wire);
        _ = server.handleRecord(rx_buf[0..app_wire.len], &out) catch |e| break e;

        const cloned = try peer_tx.clone();
        peer_tx.deinit();
        peer_tx = cloned;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);
}

// ---------------------------------------------------------------------------
// EstablishedSession extraction (#115)
// ---------------------------------------------------------------------------

// #115 — the established session must stay compact: pool users keep one
// ServerHandshake per worker and one EstablishedSession per live connection.
// Measured Zig 0.15.2 aarch64-linux: 736 bytes on the OpenSSL lane against
// ServerHandshake's 19,408. The record layers embed backend AEAD contexts,
// so the absolute number shifts by lane (inline EVP_AEAD_CTXs on AWS-LC and
// BoringSSL make it larger); the 2 KiB bound and the 10x ratio hold on
// OpenSSL, AWS-LC, and BoringSSL.
test "EstablishedSession: struct stays compact against the handshake engine" {
    try testing.expect(@sizeOf(EstablishedSession) < 2 * 1024);
    try testing.expect(@sizeOf(EstablishedSession) * 10 < @sizeOf(ServerHandshake));
}

fn expectSameEstablishedEvent(expected: Event, actual: Event) !void {
    try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .application_data => |data| {
            try testing.expectEqualSlices(u8, data, actual.application_data);
        },
        .key_update => |update| {
            try testing.expectEqual(update.rx, actual.key_update.rx);
            try testing.expectEqual(update.tx, actual.key_update.tx);
            if (update.response) |response| {
                try testing.expectEqualSlices(u8, response, actual.key_update.response.?);
            } else try testing.expect(actual.key_update.response == null);
        },
        .none, .closed, .write => {},
    }
}

// #138 — per-connection memory is a published consumer number (handoff
// holds one EstablishedSession per live connection), so these structs must
// not grow by accident. The HMAC pad states for the key schedule are
// stack-local to one derivation and never land in them. Ceilings are the
// sizes measured at the #138 change on aarch64-linux: OpenSSL 3.6.4,
// AWS-LC 5.9.0, BoringSSL 0.20260803.0. A deliberate growth updates them.
// #161 added 16 bytes to ServerHandshake (PskEntry.alpn).
// The suite gained the two handshake traffic secrets (+96 bytes) so the step
// core can hand them out; the ceilings move with it deliberately.
test "per-connection structs stay within their measured sizes" {
    const Ceiling = struct { server: usize, established: usize, suite: usize };
    const ceiling: Ceiling = switch (backend.active) {
        .openssl, .@"openssl-approved" => .{ .server = 19528, .established = 808, .suite = 616 },
        .@"aws-lc", .@"aws-lc-approved" => .{ .server = 21232, .established = 1944, .suite = 616 },
        .boringssl => .{ .server = 21192, .established = 1920, .suite = 608 },
        // No measured native layout belongs to this libcrypto table yet.
        .native => return error.SkipZigTest,
    };
    try testing.expect(@sizeOf(ServerHandshake) <= ceiling.server);
    try testing.expect(@sizeOf(EstablishedSession) <= ceiling.established);
    try testing.expect(@sizeOf(Suite) <= ceiling.suite);
}

// RFC 8446 §4.6.3, §5.1, §6.1 — the extracted session runs the same connected
// code paths as the handshake engine. connectedTestServer is deterministic
// (fixed keypairs, zero random), so one scripted record sequence drives a
// kept-connected control engine and an extracted session in parallel; every
// event — including the KeyUpdate response record bytes, which pin the TX key
// and sequence continuity — must match exactly.
test "extractEstablished: connected events match the handshake engine" {
    var control = try connectedTestServer();
    defer control.deinit();
    var source = try connectedTestServer();
    var client_tx = try source.rx.clone();
    defer client_tx.deinit();
    var session = source.extractEstablished();
    defer session.deinit();
    source.deinit();

    var wire_buf: [128]u8 = undefined;
    var rx_buf: [128]u8 = undefined;
    var control_out: [128]u8 = undefined;
    var session_out: [128]u8 = undefined;

    // Inbound application data classifies identically.
    const app_wire = try client_tx.encrypt(.application_data, "ping", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const control_ev = try control.handleRecord(rx_buf[0..app_wire.len], &control_out);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const session_ev = try session.handle(rx_buf[0..app_wire.len], &session_out);
    try expectSameEstablishedEvent(control_ev, session_ev);

    // An update_requested KeyUpdate ratchets RX and elicits the same response
    // record under the same old TX key and sequence (§4.6.3).
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const control_ku = try control.handleRecord(rx_buf[0..ku_wire.len], &control_out);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const session_ku = try session.handle(rx_buf[0..ku_wire.len], &session_out);
    try expectSameEstablishedEvent(control_ku, session_ku);
    control.completeWrite();
    session.completeWrite();

    // The ratcheted epochs stay aligned: the peer's next record decrypts on
    // both engines.
    var client_tx_next = try control.rx.clone();
    defer client_tx_next.deinit();
    const after_wire = try client_tx_next.encrypt(.application_data, "after", &wire_buf);
    @memcpy(rx_buf[0..after_wire.len], after_wire);
    const control_after = try control.handleRecord(rx_buf[0..after_wire.len], &control_out);
    @memcpy(rx_buf[0..after_wire.len], after_wire);
    const session_after = try session.handle(rx_buf[0..after_wire.len], &session_out);
    try expectSameEstablishedEvent(control_after, session_after);

    // close_notify closes both cleanly (§6.1).
    const close_notify = [_]u8{ 0x01, 0x00 };
    const close_wire = try client_tx_next.encrypt(.alert, &close_notify, &wire_buf);
    @memcpy(rx_buf[0..close_wire.len], close_wire);
    const control_close = try control.handleRecord(rx_buf[0..close_wire.len], &control_out);
    @memcpy(rx_buf[0..close_wire.len], close_wire);
    const session_close = try session.handle(rx_buf[0..close_wire.len], &session_out);
    try expectSameEstablishedEvent(control_close, session_close);
}

// RFC 8446 §4.6.3 — the extracted session owns the traffic record layers and
// their backend contexts; the pooled handshake engine can be deinit'd
// immediately without double-freeing them, and the session stays fully live.
test "extractEstablished: engine is consumed and immediate deinit is safe" {
    var server = try connectedTestServer();
    try testing.expect(server.isConnected());
    var session = server.extractEstablished();
    defer session.deinit();
    try testing.expect(!server.isConnected());
    server.deinit();

    var client_tx = try session.rx.clone();
    defer client_tx.deinit();
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const app_wire = try client_tx.encrypt(.application_data, "live", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "live", ev.application_data);

    var out: [64]u8 = undefined;
    _ = try session.sendApplicationData("ack", &out);
    try testing.expect(session.hasPendingWrite());
    session.completeWrite();
}

// #81/#115 — extraction wipes the record-layer bytes left behind in the
// consumed engine immediately, without freeing the moved contexts: on the
// inline-context backends (AWS-LC, BoringSSL) those bytes are the live
// traffic keys, and on OpenSSL they are the key/IV duplicates plus stale
// context pointers. The session's moved copies stay live. The all-zero
// assertion is deliberately exact so it also fails under Debug
// `= undefined` poison (0xaa) and under ReleaseFast, where `= undefined`
// is a no-op — see the ReleaseFast mutation record in PRODUCTION_READINESS.
test "extractEstablished: moved-from rx/tx are wiped, the session's copies stay live" {
    var server = try connectedTestServer();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&server.rx), 0));
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&server.tx), 0));

    var session = server.extractEstablished();
    defer session.deinit();

    // Assert before deinit: deinit's `self.* = undefined` would overwrite
    // the very bytes under test.
    try testing.expect(mem.allEqual(u8, mem.asBytes(&server.rx), 0));
    try testing.expect(mem.allEqual(u8, mem.asBytes(&server.tx), 0));
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&session.rx), 0));
    try testing.expect(!mem.allEqual(u8, mem.asBytes(&session.tx), 0));
    server.deinit();

    // The moved copies are the live ones: application data still flows
    // through the session after the source was wiped.
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const app_wire = try client_tx.encrypt(.application_data, "live", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "live", ev.application_data);
}

// RFC 8446 §4.6.3 — receive() defers the update_requested response: the
// obligation carries into the session and blocks application writes until the
// caller serializes its own response.
test "extractEstablished: deferred KeyUpdate obligation blocks application writes" {
    var server = try connectedTestServer();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    // The client's update_requested KeyUpdate is received by the handshake
    // engine before extraction, deferring the response (§4.6.3)…
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var wire_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ev = try server.receiveRecord(rx_buf[0..ku_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, ev.key_update);
    try testing.expect(server.hasPendingKeyUpdateResponse());

    // …and the obligation must carry into the extracted session.
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();
    try testing.expect(session.hasPendingKeyUpdateResponse());

    var out: [64]u8 = undefined;
    try testing.expectError(
        error.PendingKeyUpdateResponse,
        session.sendApplicationData("blocked", &out),
    );
    _ = try session.sendKeyUpdate(&out, .update_not_requested);
    session.completeWrite();
    try testing.expect(!session.hasPendingKeyUpdateResponse());
    _ = try session.sendApplicationData("resumed", &out);
    session.completeWrite();
}

// RFC 8446 §4.6.3 — the consecutive-KeyUpdate flood cap carries into the
// extracted session, and non-empty application data resets it.
test "extractEstablished: KeyUpdate flood cap survives extraction and resets on app data" {
    var server = try connectedTestServer();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    var peer_tx = try session.rx.clone();
    defer peer_tx.deinit();
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_not_requested),
    };

    var i: usize = 0;
    const result = while (i < max_post_handshake_messages + 1) : (i += 1) {
        const ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
        @memcpy(rx_buf[0..ku_wire.len], ku_wire);
        _ = session.receive(rx_buf[0..ku_wire.len]) catch |e| break e;
        const next = try session.rx.clone();
        peer_tx.deinit();
        peer_tx = next;
    } else error.NoError;
    try testing.expectEqual(error.TooManyKeyUpdates, result);

    // The rejected KeyUpdate did not ratchet RX, so the peer is still on the
    // live epoch. Non-empty application data resets the cap (§4.6.3)…
    const app_wire = try peer_tx.encrypt(.application_data, "reset", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const app_ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "reset", app_ev.application_data);

    // …and the next KeyUpdate is accepted again.
    const ku_wire = try peer_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ku_ev = try session.receive(rx_buf[0..ku_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_not_requested, ku_ev.key_update);
}

// RFC 8446 §5.1 — a KeyUpdate fragmented across records may straddle the
// extraction point: the reassembly fragment carries into the session and the
// completed message ratchets RX exactly as before extraction.
test "extractEstablished: KeyUpdate fragment carries across extraction" {
    var server = try connectedTestServer();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const part1 = try client_tx.encrypt(.handshake, ku[0..2], &wire_buf);
    @memcpy(rx_buf[0..part1.len], part1);
    try testing.expectEqual(ReceiveEvent.none, try server.receiveRecord(rx_buf[0..part1.len]));
    try testing.expectEqual(@as(usize, 2), server.ku_frag.len);

    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    const part2 = try client_tx.encrypt(.handshake, ku[2..5], &wire_buf);
    @memcpy(rx_buf[0..part2.len], part2);
    const ev = try session.receive(rx_buf[0..part2.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, ev.key_update);
    try testing.expect(session.hasPendingKeyUpdateResponse());
}

// RFC 8446 §5.1 — the record-boundary and fragment rules hold after
// extraction: a KeyUpdate must be the last message in its record, and
// application data cannot interleave into a pending KeyUpdate fragment.
test "extractEstablished: KeyUpdate record-boundary and fragment rules hold" {
    var server = try connectedTestServer();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const ku_type = @backingInt(HandshakeType.key_update);
    const ku_requested = @backingInt(KeyUpdateRequest.update_requested);

    // A trailing byte after a complete KeyUpdate in the same record.
    const trailing = [_]u8{ ku_type, 0x00, 0x00, 0x01, ku_requested, 0xff };
    const trailing_wire = try client_tx.encrypt(.handshake, &trailing, &wire_buf);
    @memcpy(rx_buf[0..trailing_wire.len], trailing_wire);
    try testing.expectError(error.UnexpectedMessage, session.receive(rx_buf[0..trailing_wire.len]));

    // A zero-length handshake record.
    const empty_wire = try client_tx.encrypt(.handshake, "", &wire_buf);
    @memcpy(rx_buf[0..empty_wire.len], empty_wire);
    try testing.expectError(error.UnexpectedMessage, session.receive(rx_buf[0..empty_wire.len]));

    // Application data interleaved into a pending fragment.
    const part_wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    @memcpy(rx_buf[0..part_wire.len], part_wire);
    try testing.expectEqual(ReceiveEvent.none, try session.receive(rx_buf[0..part_wire.len]));
    const app_wire = try client_tx.encrypt(.application_data, "mid", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    try testing.expectError(error.UnexpectedMessage, session.receive(rx_buf[0..app_wire.len]));
}

// RFC 8446 §6.1, §6.2 — close_notify closes cleanly and never replaces the
// recorded peer alert; a fatal alert surfaces as PeerAlert with the alert
// retained for diagnostics.
test "extractEstablished: close_notify and fatal alerts keep server semantics" {
    var server = try connectedTestServer();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    try testing.expect(session.lastPeerAlert() == null);
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;

    const fatal = [_]u8{ 0x02, 0x0a }; // fatal, unexpected_message
    const fatal_wire = try client_tx.encrypt(.alert, &fatal, &wire_buf);
    @memcpy(rx_buf[0..fatal_wire.len], fatal_wire);
    try testing.expectError(error.PeerAlert, session.receive(rx_buf[0..fatal_wire.len]));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        session.lastPeerAlert(),
    );

    const close_notify = [_]u8{ 0x01, 0x00 };
    const close_wire = try client_tx.encrypt(.alert, &close_notify, &wire_buf);
    @memcpy(rx_buf[0..close_wire.len], close_wire);
    try testing.expectEqual(ReceiveEvent.closed, try session.receive(rx_buf[0..close_wire.len]));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        session.lastPeerAlert(),
    );
}

// RFC 8446 §4.6.3, §6.1 — the session's own TX paths: alert emission rides the
// pending-write latch, and ratchetTx advances the epoch after an externally
// sent KeyUpdate.
test "extractEstablished: sendAlert latches and ratchetTx advances the TX epoch" {
    var server = try connectedTestServer();
    var client_rx = try server.tx.clone();
    defer client_rx.deinit();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();

    var out: [128]u8 = undefined;
    var rec_buf: [128]u8 = undefined;
    const alert_record = try session.sendAlert(.close_notify, &out);
    try testing.expect(session.hasPendingWrite());
    try testing.expectError(error.PendingWrite, session.sendAlert(.close_notify, &out));
    try testing.expectError(error.PendingWrite, session.ratchetTx(.update_not_requested));
    @memcpy(rec_buf[0..alert_record.len], alert_record);
    const dec = try client_rx.decrypt(rec_buf[0..alert_record.len]);
    try testing.expectEqual(.alert, dec.content_type);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x00 }, dec.content);
    session.completeWrite();

    // ratchetTx after an externally sent KeyUpdate: the next record is under
    // the new epoch — undecryptable by the old peer key, decryptable by a
    // fresh clone taken before the send (§4.6.3, §5.3).
    try session.ratchetTx(.update_requested);
    var client_rx_next = try session.tx.clone();
    defer client_rx_next.deinit();
    const app_record = try session.sendApplicationData("next epoch", &out);
    session.completeWrite();
    @memcpy(rec_buf[0..app_record.len], app_record);
    try testing.expectError(
        error.AuthenticationFailed,
        client_rx.decrypt(rec_buf[0..app_record.len]),
    );
    @memcpy(rec_buf[0..app_record.len], app_record);
    const dec_next = try client_rx_next.decrypt(rec_buf[0..app_record.len]);
    try testing.expectEqualSlices(u8, "next epoch", dec_next.content);
}

// RFC 8446 §4.6.3, §7.2 — the SHA-384 arm ratchets through the extracted
// session exactly like the SHA-256 default.
test "extractEstablished: SHA-384 suite ratchets and exchanges app data" {
    var server = try connectedTestServerSha384();
    try testing.expect(server.suite_state == .sha384);
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var session = server.extractEstablished();
    defer session.deinit();
    server.deinit();
    try testing.expect(session.suite == .sha384);

    const ku = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    var wire_buf: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    const ku_wire = try client_tx.encrypt(.handshake, &ku, &wire_buf);
    @memcpy(rx_buf[0..ku_wire.len], ku_wire);
    const ku_ev = try session.receive(rx_buf[0..ku_wire.len]);
    try testing.expectEqual(KeyUpdateRequest.update_requested, ku_ev.key_update);
    try testing.expect(session.hasPendingKeyUpdateResponse());

    // The ratcheted SHA-384 RX epoch accepts the peer's next record.
    var client_tx_next = try session.rx.clone();
    defer client_tx_next.deinit();
    const app_wire = try client_tx_next.encrypt(.application_data, "sha384", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const app_ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "sha384", app_ev.application_data);

    var out: [64]u8 = undefined;
    _ = try session.sendKeyUpdate(&out, .update_not_requested);
    session.completeWrite();
    try testing.expect(!session.hasPendingKeyUpdateResponse());
}

// RFC 8446 §4.6.1 — ticket issuance happens before extraction: the handshake
// engine prepares and sends the ticket, the client accepts it, and the
// extracted session keeps serving application data on the same connection.
test "extractEstablished: NewSessionTicket is issued before extraction" {
    var pair = try connectedTestPair();
    var prepared = try pair.server.deriveTicketPsk();
    defer prepared.secureZero();
    var server_out: [512]u8 = undefined;
    const record = try pair.server.sendNewSessionTicket(
        &prepared,
        .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "opaque-ticket",
        },
        &server_out,
    );
    pair.server.completeWrite();
    var client_out: [128]u8 = undefined;
    const event = try pair.client.handleRecord(server_out[0..record.len], &client_out);
    switch (event) {
        .new_session_ticket => {},
        else => return error.UnexpectedEvent,
    }

    var session = pair.server.extractEstablished();
    defer session.deinit();
    pair.server.deinit();
    defer pair.client.deinit();

    var wire_buf: [64]u8 = undefined;
    const app_wire = try pair.client.sendApplicationData("after ticket", &wire_buf);
    pair.client.completeWrite();
    var rx_buf: [64]u8 = undefined;
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try session.receive(rx_buf[0..app_wire.len]);
    try testing.expectEqualSlices(u8, "after ticket", ev.application_data);
}

// RFC 8446 §4.6.3 — simultaneous KeyUpdate messages are legal; each side
// ratchets independent send/receive traffic keys and remains connected.
test "key update: simultaneous update_requested remains connected" {
    var pair = try connectedTestPair();
    defer pair.client.deinit();
    defer pair.server.deinit();
    try testing.expect(pair.client.isConnected());
    try testing.expect(pair.server.isConnected());

    var client_update_buf: [64]u8 = undefined;
    const client_update = try pair.client.sendKeyUpdate(&client_update_buf, .update_requested);
    var client_update_wire: [64]u8 = undefined;
    @memcpy(client_update_wire[0..client_update.len], client_update);
    pair.client.completeWrite();

    var server_update_buf: [64]u8 = undefined;
    const server_update = try pair.server.sendKeyUpdate(&server_update_buf, .update_requested);
    var server_update_wire: [64]u8 = undefined;
    @memcpy(server_update_wire[0..server_update.len], server_update);
    pair.server.completeWrite();

    var server_out: [64]u8 = undefined;
    const server_event = try pair.server.handleRecord(
        client_update_wire[0..client_update.len],
        &server_out,
    );
    const server_response = switch (server_event) {
        .key_update => |ku| ku.response.?,
        else => return error.UnexpectedEvent,
    };
    var server_response_wire: [64]u8 = undefined;
    @memcpy(server_response_wire[0..server_response.len], server_response);
    pair.server.completeWrite();

    var client_out: [64]u8 = undefined;
    const client_event = try pair.client.handleRecord(
        server_update_wire[0..server_update.len],
        &client_out,
    );
    const client_response = switch (client_event) {
        .key_update => |ku| ku.response.?,
        else => return error.UnexpectedEvent,
    };
    var client_response_wire: [64]u8 = undefined;
    @memcpy(client_response_wire[0..client_response.len], client_response);
    pair.client.completeWrite();

    // The peer's response KeyUpdate(update_not_requested) surfaces as
    // key_update with rx=true, tx=false, response=null.
    const client_final = try pair.client.handleRecord(
        server_response_wire[0..server_response.len],
        &client_out,
    );
    try testing.expect(client_final == .key_update);
    try testing.expectEqual(true, client_final.key_update.rx);
    try testing.expectEqual(false, client_final.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), client_final.key_update.response);

    const server_final = try pair.server.handleRecord(
        client_response_wire[0..client_response.len],
        &server_out,
    );
    try testing.expect(server_final == .key_update);
    try testing.expectEqual(true, server_final.key_update.rx);
    try testing.expectEqual(false, server_final.key_update.tx);
    try testing.expectEqual(@as(?[]const u8, null), server_final.key_update.response);

    var client_app_buf: [64]u8 = undefined;
    const client_app = try pair.client.sendApplicationData("client pong", &client_app_buf);
    var client_app_wire: [64]u8 = undefined;
    @memcpy(client_app_wire[0..client_app.len], client_app);
    pair.client.completeWrite();
    try testing.expectEqualStrings(
        "client pong",
        try pair.server.receiveApplicationData(client_app_wire[0..client_app.len]),
    );

    var server_app_buf: [64]u8 = undefined;
    const server_app = try pair.server.sendApplicationData("server pong", &server_app_buf);
    var server_app_wire: [64]u8 = undefined;
    @memcpy(server_app_wire[0..server_app.len], server_app);
    pair.server.completeWrite();
    const app_event = try pair.client.handleRecord(server_app_wire[0..server_app.len], &client_out);
    try testing.expectEqualStrings("server pong", app_event.application_data);
}

// RFC 8446 Appendix A — server state machine must reject arbitrary inbound
// records without panics.
fn fuzzHandleRecord(_: void, input: []const u8) anyerror!void {
    const key_seed: [32]u8 = @splat(0x42);
    const keypair = x25519.KeyPair.generateDeterministic(.init(key_seed)) catch unreachable;
    var server: ServerHandshake = .init(.{}, try testConfig(keypair));
    defer server.deinit();

    var record_buf: [max_out_len + 64]u8 = undefined;
    const n = @min(input.len, record_buf.len);
    @memcpy(record_buf[0..n], input[0..n]);
    var out: [4096]u8 = undefined;
    _ = server.handleRecord(record_buf[0..n], &out) catch return;
}

// RFC 8446 Appendix A — malformed server inputs are covered by fuzzing.
test "fuzz: ServerHandshake.handleRecord rejects arbitrary input" {
    try fuzz_compat.fuzzBytes(fuzzHandleRecord, {}, .{});
}

// RFC 8446 Appendix A — connected-state encrypted dispatch must reject
// arbitrary post-auth records without panics.
fn fuzzConnectedHandleRecord(_: void, input: []const u8) anyerror!void {
    var server = try connectedTestServer();
    defer server.deinit();

    var record_buf: [max_out_len + 64]u8 = undefined;
    const n = @min(input.len, record_buf.len);
    @memcpy(record_buf[0..n], input[0..n]);
    var out: [4096]u8 = undefined;
    _ = server.handleRecord(record_buf[0..n], &out) catch return;
}

test "fuzz: connected ServerHandshake.handleRecord rejects arbitrary input" {
    var server = try connectedTestServer();
    defer server.deinit();

    var app_tx = try server.rx.clone();
    defer app_tx.deinit();
    var app_buf: [64]u8 = undefined;
    const app = try app_tx.encrypt(.application_data, "fuzz", &app_buf);

    var ku_tx = try server.rx.clone();
    defer ku_tx.deinit();
    var ku_buf: [64]u8 = undefined;
    const ku_msg = [_]u8{
        @backingInt(HandshakeType.key_update),          0x00, 0x00, 0x01,
        @backingInt(KeyUpdateRequest.update_requested),
    };
    const ku = try ku_tx.encrypt(.handshake, &ku_msg, &ku_buf);

    const corpus: []const []const u8 = &.{
        app,
        ku,
        &.{},
        &.{ 23, 0x03, 0x03, 0x00, 0x04 },
    };
    try fuzz_compat.fuzzBytes(fuzzConnectedHandleRecord, {}, .{ .corpus = corpus });
}

test "application data: server sends and receives" {
    var server = try connectedTestServer();
    defer server.deinit();
    try testing.expect(server.isConnected());

    var server_wire: [128]u8 = undefined;
    var server_rx = try server.tx.clone();
    defer server_rx.deinit();
    const sent = try server.sendApplicationData("hello", &server_wire);
    const dec_sent = try server_rx.decrypt(server_wire[0..sent.len]);
    try testing.expectEqual(.application_data, dec_sent.content_type);
    try testing.expectEqualStrings("hello", dec_sent.content);

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var client_wire: [128]u8 = undefined;
    const incoming = try client_tx.encrypt(.application_data, "world", &client_wire);
    try testing.expectEqualStrings(
        "world",
        try server.receiveApplicationData(client_wire[0..incoming.len]),
    );
}

fn expectInMemoryAuthenticatedHandshake(suite: CipherSuite) !void {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.offerAlpn(&.{"h2"});
    client.policy.insecure_no_chain_anchor = true;
    var client_out: [1024]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    server.supportAlpn(&.{"h2"});
    const suites = [_]CipherSuite{suite};
    server.supportSuites(&suites);
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(suite, server.suite);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    const signer_api = signer.signer();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer_api,
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expect(server.isConnected());
    try testing.expectEqualStrings("h2", client.selectedAlpnProtocol().?);
    try testing.expectEqualStrings("h2", server.selectedAlpnProtocol().?);

    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );

    const server_app = try server.sendApplicationData("pong", &server_out);
    var server_app_mut: [128]u8 = undefined;
    @memcpy(server_app_mut[0..server_app.len], server_app);
    const ev = try client.handleRecord(server_app_mut[0..server_app.len], &client_out);
    try testing.expectEqualStrings("pong", ev.application_data);
}

// RFC 8446 §4.6.3, §7.2 — full KeyUpdate round trip over an in-memory
// connection. The server initiates KeyUpdate(update_requested); the client
// responds with KeyUpdate(update_not_requested); both sides ratchet both
// traffic keys; application data flows under the new keys.
fn expectInMemoryKeyUpdateRoundTrip(suite: CipherSuite) !void {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(client_keypair),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    const suites = [_]CipherSuite{suite};
    server.supportSuites(&suites);
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());

    // Server initiates KeyUpdate(update_requested) — encrypted under the
    // current server TX key, then server TX ratchets.
    const ku_record = try server.sendKeyUpdate(&server_out, .update_requested);
    server.completeWrite();

    // Client receives the KeyUpdate, ratchets RX, responds with its own
    // KeyUpdate(update_not_requested) under the old client TX key, then
    // client TX ratchets.
    var ku_mut: [128]u8 = undefined;
    @memcpy(ku_mut[0..ku_record.len], ku_record);
    const ku_ev = try client.handleRecord(ku_mut[0..ku_record.len], &client_out);
    try testing.expect(ku_ev == .key_update);
    try testing.expectEqual(true, ku_ev.key_update.rx);
    try testing.expectEqual(true, ku_ev.key_update.tx);
    const ku_resp = ku_ev.key_update.response.?;
    client.completeWrite();

    // Server receives the client's KeyUpdate response — ratchets RX.
    var ku_resp_mut: [128]u8 = undefined;
    @memcpy(ku_resp_mut[0..ku_resp.len], ku_resp);
    const ku_resp_ev = try server.handleRecord(ku_resp_mut[0..ku_resp.len], &server_out);
    try testing.expect(ku_resp_ev == .key_update);
    try testing.expectEqual(true, ku_resp_ev.key_update.rx);
    try testing.expectEqual(false, ku_resp_ev.key_update.tx);

    // Application data under the new keys: client → server.
    const app1 = try client.sendApplicationData("after-ku", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "after-ku",
        try server.receiveApplicationData(client_out[0..app1.len]),
    );

    // Application data under the new keys: server → client.
    const app2 = try server.sendApplicationData("pong-ku", &server_out);
    var app2_mut: [128]u8 = undefined;
    @memcpy(app2_mut[0..app2.len], app2);
    const app2_ev = try client.handleRecord(app2_mut[0..app2.len], &client_out);
    try testing.expectEqualStrings("pong-ku", app2_ev.application_data);
}
test "in-memory authenticated client-server handshake reaches app data" {
    try expectInMemoryAuthenticatedHandshake(.aes_128_gcm_sha256);
}

// RFC 8446 §9.1 — all mandatory TLS 1.3 cipher suites complete the full handshake.
test "in-memory authenticated client-server handshake suite matrix" {
    for (root.capabilities.cipher_suites) |suite| {
        try expectInMemoryAuthenticatedHandshake(suite);
    }
}

// RFC 8446 §4.6.3, §7.2 — server-initiated KeyUpdate(update_requested) over a
// real in-memory connection: the client must respond with its own
// KeyUpdate(update_not_requested), both sides ratchet TX and RX keys, and
// application data flows under the new keys. Tested across all three
// mandatory cipher suites — the ChaCha20-Poly1305 case is specifically
// included because TLS-Anvil's respondsWithValidKeyUpdate found a
// BoringSSL-specific failure under ChaCha20 that the AES-only unit tests
// missed (#71).
test "in-memory KeyUpdate round trip across all cipher suites" {
    for (root.capabilities.cipher_suites) |suite| {
        try expectInMemoryKeyUpdateRoundTrip(suite);
    }
}

const ExternalPskTestLookup = struct {
    identity: []const u8,
    psk: []const u8,
    cipher_suite: CipherSuite,

    fn get(context: *anyopaque, identity: []const u8) ?PskEntry {
        const self: *ExternalPskTestLookup = @ptrCast(@alignCast(context));
        if (!mem.eql(u8, identity, self.identity)) return null;
        return .{
            .psk = self.psk,
            .cipher_suite = self.cipher_suite,
            .kind = .external,
            .max_early_data_size = null,
            .alpn = null,
        };
    }

    fn pskLookup(self: *ExternalPskTestLookup) PskLookup {
        return .{ .context = self, .lookup = get };
    }
};

fn expectExternalPskFlight(rx: *RecordLayer, record: []const u8) !void {
    var wire: [4096]u8 = undefined;
    @memcpy(wire[0..record.len], record);
    const decrypted = try rx.decrypt(wire[0..record.len]);
    try testing.expectEqual(.handshake, decrypted.content_type);
    var reader: HandshakeReader = .init(decrypted.content);
    try testing.expectEqual(.encrypted_extensions, (try reader.next()).?.type);
    try testing.expectEqual(.finished, (try reader.next()).?.type);
    try testing.expect((try reader.next()) == null);
}

// RFC 8446 §2.2, §4.2.11.1 — an external PSK authenticates both peers without
// a server certificate, and psk_dhe_ke still permits application data.
test "external PSK handshake needs no server credentials" {
    const identity = "nvme0n1";
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var certificate_storage: [1024]u8 = undefined;
    client.usePeerCertificateBuffer(&certificate_storage);
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithExternalPsk(
        identity,
        &psk,
        .aes_128_gcm_sha256,
        &client_out,
    );
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(.generate()), .random = .zero },
    );
    defer server.deinit();
    try testing.expect(server.server_credentials == .none);
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    server.completeWrite();
    try testing.expect(server.selected_psk != null);
    try client.processServerHello(sh_record[frame.header_len..]);

    var flight_rx = try server.tx.clone();
    defer flight_rx.deinit();
    const flight = (try server.sendPreparedServerFlight(&server_out)).?;
    try expectExternalPskFlight(&flight_rx, flight);
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expectEqual(@as(usize, 0), client.peerCertificateChain().len);

    const ping = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings("ping", try server.receiveApplicationData(
        client_out[0..ping.len],
    ));
    const pong = try server.sendApplicationData("pong", &server_out);
    server.completeWrite();
    var pong_wire: [128]u8 = undefined;
    @memcpy(pong_wire[0..pong.len], pong);
    const pong_event = try client.handleRecord(pong_wire[0..pong.len], &client_out);
    try testing.expectEqualStrings("pong", pong_event.application_data);
}

// RFC 8446 §4.2.11.2 — a PSK is bound to one hash, and the server skips an
// entry that no offered suite can use. A default server prefers AES-128, so a
// SHA-384 PSK completes only on a server configured for
// TLS_AES_256_GCM_SHA384. This is the case the guide documents.
test "external PSK with a SHA-384 key completes on a SHA-384 server" {
    const identity = "nvme0n2";
    const psk: [48]u8 = @splat(0x5a);
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var certificate_storage: [1024]u8 = undefined;
    client.usePeerCertificateBuffer(&certificate_storage);
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithExternalPsk(
        identity,
        &psk,
        .aes_256_gcm_sha384,
        &client_out,
    );
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_256_gcm_sha384,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(.generate()), .random = .zero },
    );
    defer server.deinit();
    server.supportSuites(&.{.aes_256_gcm_sha384});
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    server.completeWrite();
    try testing.expect(server.selected_psk != null);
    try client.processServerHello(sh_record[frame.header_len..]);

    var flight_rx = try server.tx.clone();
    defer flight_rx.deinit();
    const flight = (try server.sendPreparedServerFlight(&server_out)).?;
    try expectExternalPskFlight(&flight_rx, flight);
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expectEqual(@as(usize, 0), client.peerCertificateChain().len);

    const ping = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings("ping", try server.receiveApplicationData(
        client_out[0..ping.len],
    ));
    const pong = try server.sendApplicationData("pong", &server_out);
    server.completeWrite();
    var pong_wire: [128]u8 = undefined;
    @memcpy(pong_wire[0..pong.len], pong);
    const pong_event = try client.handleRecord(pong_wire[0..pong.len], &client_out);
    try testing.expectEqualStrings("pong", pong_event.application_data);
}

// RFC 8446 §4.2.11 — an unknown external identity declines PSK authentication
// and falls through to the certificate flight.
test "external PSK decline falls through to certificates" {
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var certificate_storage: [1024]u8 = undefined;
    client.usePeerCertificateBuffer(&certificate_storage);
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithExternalPsk(
        "unknown",
        &psk,
        .aes_128_gcm_sha256,
        &client_out,
    );
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = "different",
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(.generate()), .random = .zero },
    );
    defer server.deinit();
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    try server.setCredentials(&.{serverEcdsaCertDer()}, signer.signer());
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    server.completeWrite();
    try testing.expect(server.selected_psk == null);
    try client.processServerHello(sh_record[frame.header_len..]);

    const flight = (try server.sendPreparedServerFlight(&server_out)).?;
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
    try testing.expectEqual(@as(usize, 1), client.peerCertificateChain().len);
}

// RFC 8446 §4.2.11.2, §6.2 — a bad binder for a known external identity is a
// cryptographic failure and receives decrypt_error, not certificate fallback.
test "external PSK binder tamper aborts with decrypt_error" {
    const identity = "nvme0n1";
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithExternalPsk(
        identity,
        &psk,
        .aes_128_gcm_sha256,
        &client_out,
    );
    client_out[ch_record.len - 1] ^= 1;

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup() },
        .{ .keypairs = try .init(.generate()), .random = .zero },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    try testing.expectError(
        error.InvalidPskBinder,
        server.acceptClientHello(ch_record, &server_out),
    );
    const description = alert.alertForError(error.InvalidPskBinder).?;
    try testing.expectEqual(.decrypt_error, description);
    const alert_record = try server.sendAlert(description, &server_out);
    const header = try frame.parseHeader(alert_record);
    try testing.expectEqual(.alert, header.content_type);
    const received = try alert.parse(alert_record[frame.header_len..]);
    try testing.expectEqual(.fatal, received.level);
    try testing.expectEqual(.decrypt_error, received.description);
}

const ExternalHrrBinderCase = enum { valid, tampered };

fn expectExternalPskHrr(case: ExternalHrrBinderCase) !void {
    const group: NamedGroup = .secp256r1_mlkem768;
    if (!capabilities.supportsHybridGroup(.server, group)) return error.SkipZigTest;
    const identity = "nvme0n1";
    const psk: [32]u8 = @splat(0x42);
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &.{group}, .initial_key_share = null },
    });
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch1_record = try client.startWithExternalPsk(
        identity,
        &psk,
        .aes_128_gcm_sha256,
        &client_out,
    );
    client.completeWrite();

    var lookup: ExternalPskTestLookup = .{
        .identity = identity,
        .psk = &psk,
        .cipher_suite = .aes_128_gcm_sha256,
    };
    var server: ServerHandshake = .init(
        .{ .psk_lookup = lookup.pskLookup(), .hybrid_groups = &.{group} },
        .{ .keypairs = try .init(.generate()), .random = .zero },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const hrr_record = try server.acceptClientHello(ch1_record, &server_out);
    try testing.expect(server.selected_psk == null);
    var hrr_wire: [4096]u8 = undefined;
    @memcpy(hrr_wire[0..hrr_record.len], hrr_record);
    const hrr_event = try client.handleRecord(hrr_wire[0..hrr_record.len], &client_out);
    const ch2_record = switch (hrr_event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    if (case == .tampered) client_out[ch2_record.len - 1] ^= 1;

    const sh_record = server.acceptClientHello(ch2_record, &server_out) catch |err| {
        try testing.expectEqual(.tampered, case);
        try testing.expectEqual(error.InvalidPskBinder, err);
        return;
    };
    try testing.expectEqual(.valid, case);
    try testing.expect(server.selected_psk != null);
    server.completeWrite();
    try client.processServerHello(sh_record[frame.header_len..]);

    var flight_rx = try server.tx.clone();
    defer flight_rx.deinit();
    const flight = (try server.sendPreparedServerFlight(&server_out)).?;
    try expectExternalPskFlight(&flight_rx, flight);
    server.completeWrite();
    const event = try client.handleRecord(server_out[0..flight.len], &client_out);
    const client_finished = switch (event) {
        .write => |record| record,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(client.isConnected());
    try testing.expect(server.isConnected());
}

// RFC 8446 §4.1.2, §4.2.11.2, §7.1 — ClientHello2 retains the external PSK
// kind and recomputes its binder over the retry transcript.
test "external PSK survives HelloRetryRequest" {
    try expectExternalPskHrr(.valid);
}

// RFC 8446 §4.2.11.2, §6.2 — a bad external binder in ClientHello2 aborts.
test "external PSK binder tamper in ClientHello2 aborts" {
    try expectExternalPskHrr(.tampered);
}

// RFC 8446 §4.2.11 — selectPsk parses a PSK ClientHello, looks up the PSK,
// and verifies the binder over the truncated prefix.
test "selectPsk: verifies the binder for a matching PSK identity" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var out: [1024]u8 = undefined;
    const record = try client.startWithPsk(&ticket, &out, false);
    const ch_msg = record[frame.header_len..];
    const parsed = try client_hello.parse(ch_msg, .{});

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return PskEntry.init(self.psk, .aes_128_gcm_sha256);
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };
    const lookup: PskLookup = .{ .context = &lookup_ctx, .lookup = Lookup.l };

    const sel = try selectPsk(parsed, ch_msg, lookup, .aes_128_gcm_sha256);
    try testing.expect(sel != null);
    try testing.expectEqual(@as(usize, 0), sel.?.identity_index);
}

test "selectPsk: rejects a PSK binder that does not verify" {
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    const wrong_psk = @as([32]u8, @splat(0x42));

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&wrong_psk);
    var out: [1024]u8 = undefined;
    const record = try client.startWithPsk(&ticket, &out, false);
    const ch_msg = record[frame.header_len..];
    const parsed = try client_hello.parse(ch_msg, .{});

    const right_psk = blk: {
        const rm: hkdf.HkdfSha256.Prk = .init(.{
            0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
            0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
            0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
            0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
        });
        break :blk hkdf.HkdfSha256.resumptionPsk(rm, &.{ 0x00, 0x00 });
    };
    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return PskEntry.init(self.psk, .aes_128_gcm_sha256);
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &right_psk.data, .identity = &identity };
    const lookup: PskLookup = .{ .context = &lookup_ctx, .lookup = Lookup.l };

    try testing.expectError(
        error.InvalidPskBinder,
        selectPsk(parsed, ch_msg, lookup, .aes_128_gcm_sha256),
    );
}

// RFC 8446 §4.2.11 — the server selects the first known hash-compatible
// identity. A bad binder aborts instead of trying a later valid identity.
test "selectPsk: a bad first binder aborts before a later valid identity" {
    const offers = [_]TestPskOffer{ .{ .identity = "a" }, .{ .identity = "b" } };
    const psks = [_][32]u8{ @splat(0xa5), @splat(0x5a) };
    var base: [1024]u8 = undefined;
    const base_ch = try encodeClientHelloWithPskForTest(
        &base,
        x25519.KeyPair.generate().public_key,
        null,
        &.{},
        .psk_dhe_ke,
        "a",
        0,
        Sha256.digest_length,
        false,
    );
    var msg: [1024]u8 = undefined;
    const multi = try clientHelloWithPskIdentities(&msg, base_ch.msg, &offers, 0);
    for (&psks, 0..) |*psk, index| {
        const H = hkdf.HkdfSha256;
        const early = H.pskEarlySecret(psk);
        const binder_key = H.resumptionBinderKey(early);
        const fin_key = H.finishedKey(.{ .data = binder_key.data });
        var th: H.TranscriptHash = undefined;
        Sha256.hash(multi.msg[0..multi.binder_list_offset], &th.data, .{});
        const binder = H.binder(fin_key, &th);
        const offset = multiPskBinderOffset(multi, &offers, index);
        @memcpy(msg[offset..][0..binder.len], &binder);
    }
    msg[multiPskBinderOffset(multi, &offers, 0)] ^= 1;

    const entries = [_]RetryPskLookupEntry{
        .{ .identity = "a", .psk = &psks[0], .cipher_suite = .aes_128_gcm_sha256 },
        .{ .identity = "b", .psk = &psks[1], .cipher_suite = .aes_128_gcm_sha256 },
    };
    var table: RetryPskTable = .{ .entries = &entries };
    const lookup: PskLookup = .{ .context = &table, .lookup = RetryPskTable.lookup };
    const parsed = try client_hello.parse(multi.msg, .{});
    try testing.expectError(
        error.InvalidPskBinder,
        selectPsk(parsed, multi.msg, lookup, .aes_128_gcm_sha256),
    );
}

// RFC 8446 §4.2.11 — the binders list-length field is attacker-controlled.
// A binders_len near u16 max must not overflow the bounds-check arithmetic
// in selectPsk. Regression for the #72 class bug found by the H5 hunt: line
// 369 evaluated `2 + identities_len + 2 + binders_len` in u16 before widening.
test "selectPsk: oversized binders_len does not overflow" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var out: [1024]u8 = undefined;
    const record = try client.startWithPsk(&ticket, &out, false);
    // Work on a mutable copy of the ClientHello body (skip the record header).
    var ch_msg: [1024]u8 = undefined;
    @memcpy(ch_msg[0 .. record.len - frame.header_len], record[frame.header_len..]);
    const ch_body = ch_msg[0 .. record.len - frame.header_len];
    const parsed = try client_hello.parse(ch_body, .{});

    // Overwrite the binders_len field (2 bytes at binders_offset) with 0xFFFF.
    ch_body[parsed.binders_offset] = 0xff;
    ch_body[parsed.binders_offset + 1] = 0xff;

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return PskEntry.init(self.psk, .aes_128_gcm_sha256);
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };
    const lookup: PskLookup = .{ .context = &lookup_ctx, .lookup = Lookup.l };

    // Must return an error, not panic.
    _ = selectPsk(parsed, ch_body, lookup, .aes_128_gcm_sha256) catch return;
    return error.TestExpectedError;
}

// RFC 8446 §4.2.9 — a ClientHello with pre_shared_key but without
// psk_key_exchange_modes is invalid, and the server MUST abort.
test "PSK offer without psk_key_exchange_modes aborts" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [1024]u8 = undefined;
    const record = try client.startWithPsk(&ticket, &client_out, false);
    const mode_extension = mem.find(
        u8,
        record,
        &.{ 0x00, 0x2d, 0x00, 0x02, 0x01, 0x01 },
    ) orelse return error.TestUnexpectedResult;
    client_out[mode_extension + 1] = 0x15; // padding extension

    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [1024]u8 = undefined;
    try testing.expectError(
        error.MissingExtension,
        server.acceptClientHello(record, &server_out),
    );
}

// RFC 8446 §4.2.9, §4.6.1 — tls implements psk_dhe_ke only. A valid PSK
// offer with only psk_ke falls back to a full handshake and cannot receive a
// ticket for a mode it did not advertise.
test "PSK offer with only psk_ke disables resumption and ticket issuance" {
    const psk: [32]u8 = @splat(0x42);
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [1024]u8 = undefined;
    const record = try client.startWithPsk(&ticket, &client_out, false);
    const mode_extension = mem.find(
        u8,
        record,
        &.{ 0x00, 0x2d, 0x00, 0x02, 0x01, 0x01 },
    ) orelse return error.TestUnexpectedResult;
    client_out[mode_extension + 5] = @backingInt(client_hello.PskKeyExchangeMode.psk_ke);
    const ch_msg = record[frame.header_len..];
    const parsed = try client_hello.parse(ch_msg, .{});
    const early = hkdf.HkdfSha256.pskEarlySecret(&psk);
    const binder_key = hkdf.HkdfSha256.resumptionBinderKey(early);
    const fin_key = hkdf.HkdfSha256.finishedKey(.{ .data = binder_key.data });
    var th: hkdf.HkdfSha256.TranscriptHash = undefined;
    Sha256.hash(ch_msg[0..parsed.binders_offset], &th.data, .{});
    const binder = hkdf.HkdfSha256.binder(fin_key, &th);
    @memcpy(client_out[frame.header_len + parsed.binders_offset + 3 ..][0..binder.len], &binder);

    const Lookup = struct {
        const Context = struct {
            psk: []const u8,
            identity: []const u8,
        };
        fn lookup(context: *anyopaque, offered_identity: []const u8) ?PskEntry {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, offered_identity, ctx.identity)) return null;
            return PskEntry.init(ctx.psk, .aes_128_gcm_sha256);
        }
    };
    var lookup_context: Lookup.Context = .{ .psk = &psk, .identity = &identity };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [1024]u8 = undefined;
    _ = try server.acceptClientHello(record, &server_out);
    try testing.expect(server.selected_psk == null);

    // Isolate the post-handshake issuance guard from the rest of the full
    // handshake: removing the compatibility check must make this assertion red.
    server.state = .connected;
    switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| {
            s.resumption_master = .init(@splat(0x42));
            s.resumption_master_valid = true;
        },
        else => unreachable,
    }
    try testing.expectError(error.IncompatiblePskModes, server.deriveTicketPsk());
}

// RFC 8446 §4.4.2 — selecting a PSK does not implicitly preserve a client
// certificate identity. A server requiring fresh client authentication declines
// the PSK and completes the full certificate-authenticated handshake.
test "client authentication policy declines PSK resumption" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "client-auth-ticket";
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_signer = try signature.PrivateKey.fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.setCredentials(&.{clientEcdsaCertDer()}, client_signer.signer());
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [4096]u8 = undefined;
    const record = try client.startWithPsk(&ticket, &client_out, false);
    client.completeWrite();

    const Lookup = struct {
        const Context = struct {
            identity: []const u8,
            psk: []const u8,
        };
        fn lookup(context: *anyopaque, offered_identity: []const u8) ?PskEntry {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, offered_identity, ctx.identity)) return null;
            return PskEntry.init(ctx.psk, .aes_128_gcm_sha256);
        }
    };
    var lookup_context: Lookup.Context = .{ .identity = identity, .psk = &psk };
    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const server_hello_record = try server.acceptClientHello(record, &server_out);
    try testing.expect(server.selected_psk == null);
    try client.processServerHello(server_hello_record[frame.header_len..]);

    var server_signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer server_signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        server_signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (client_event) {
        .write => |write| write,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expect(server.isConnected());
    try testing.expect(!server.isResumed());
    try testing.expect(server.clientCertificate() != null);
}

fn expectIncompatiblePskNotSelected(
    ticket_suite: CipherSuite,
    negotiated_suite: CipherSuite,
) !void {
    const psk: [48]u8 = @splat(0x42);
    const psk_len: usize = switch (ticket_suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => 32,
        .aes_256_gcm_sha384 => 48,
    };
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, ticket_suite, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(psk[0..psk_len]);
    var client_out: [1024]u8 = undefined;
    const record = try client.startWithPsk(&ticket, &client_out, false);

    const Lookup = struct {
        const Context = struct {
            psk: []const u8,
            identity: []const u8,
            suite: CipherSuite,
        };
        fn lookup(context: *anyopaque, offered_identity: []const u8) ?PskEntry {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, offered_identity, ctx.identity)) return null;
            return PskEntry.init(ctx.psk, ctx.suite);
        }
    };
    var lookup_context: Lookup.Context = .{
        .psk = psk[0..psk_len],
        .identity = &identity,
        .suite = ticket_suite,
    };
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supportSuites(&.{negotiated_suite});
    var server_out: [1024]u8 = undefined;
    _ = try server.acceptClientHello(record, &server_out);
    try testing.expect(server.selected_psk == null);
}

// RFC 8446 §4.2.11.2 — the selected PSK and negotiated cipher suite MUST use
// the same hash. Incompatible SHA-256/SHA-384 combinations are not selected.
test "PSK selection skips cipher suites with an incompatible hash" {
    try expectIncompatiblePskNotSelected(.aes_256_gcm_sha384, .aes_128_gcm_sha256);
    try expectIncompatiblePskNotSelected(.aes_128_gcm_sha256, .aes_256_gcm_sha384);
}

// RFC 8446 §4.2.11, §7.1 — in-memory PSK resumption (psk_dhe_ke): the client
// offers a PSK, the server verifies the binder and selects it, and the
// handshake completes to connected with matching keys and application data.
test "in-memory PSK resumption reaches app data" {
    try expectInMemoryPskResumption(null, .direct, .aes_128_gcm_sha256);
}

// RFC 8446 §4.2.11, §7.1 and RFC 10024 §4 — PSK authentication composes with
// every standardized hybrid shared secret under psk_dhe_ke.
test "in-memory RFC 10024 PSK resumption matrix reaches app data" {
    const groups = [_]NamedGroup{
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
    };
    var tested = false;
    for (groups) |group| {
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;
        try expectInMemoryPskResumption(group, .direct, .aes_128_gcm_sha256);
    }
    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.1.2, §4.2.11.2 and RFC 10024 §4 — ClientHello2 preserves the
// PSK offer and recomputes its binder over the retry transcript while each
// standardized hybrid group supplies the fresh psk_dhe_ke shared secret.
test "in-memory RFC 10024 PSK resumption survives HRR" {
    const groups = [_]NamedGroup{
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
    };
    var tested = false;
    for (groups) |group| {
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;
        try expectInMemoryPskResumption(
            group,
            .hello_retry_request,
            .aes_128_gcm_sha256,
        );
    }
    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.1.2 and §4.2.11.2 — the retry binder uses the selected cipher
// suite's transcript hash. Exercise the compatible 48-byte SHA-384 path.
test "in-memory RFC 10024 SHA-384 PSK resumption survives HRR" {
    const groups = [_]NamedGroup{
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
    };
    var tested = false;
    for (groups) |group| {
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;
        try expectInMemoryPskResumption(
            group,
            .hello_retry_request,
            .aes_256_gcm_sha384,
        );
    }
    if (!tested) return error.SkipZigTest;
}

const PskHandshakePath = enum {
    direct,
    hello_retry_request,
};

fn firstObfuscatedTicketAge(parsed: client_hello.Parsed) !u32 {
    var reader: wiremod.Reader = .init(parsed.psk_ext.?);
    _ = try reader.read(u16);
    const identity_len = try reader.read(u16);
    _ = try reader.readSlice(@as(usize, identity_len));
    return reader.read(u32);
}

fn expectInMemoryPskResumption(
    hybrid_group: ?NamedGroup,
    path: PskHandshakePath,
    cipher_suite: CipherSuite,
) !void {
    var psk_storage: [48]u8 = undefined;
    const psk: []const u8 = switch (cipher_suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => blk: {
            const master: hkdf.HkdfSha256.Prk = .init(@splat(0x7d));
            const derived = hkdf.HkdfSha256.resumptionPsk(master, &.{ 0x00, 0x00 });
            @memcpy(psk_storage[0..hkdf.HkdfSha256.prk_len], &derived.data);
            break :blk psk_storage[0..hkdf.HkdfSha256.prk_len];
        },
        .aes_256_gcm_sha384 => blk: {
            const master: hkdf.HkdfSha384.Prk = .init(@splat(0x7d));
            const derived = hkdf.HkdfSha384.resumptionPsk(master, &.{ 0x00, 0x00 });
            @memcpy(psk_storage[0..hkdf.HkdfSha384.prk_len], &derived.data);
            break :blk psk_storage[0..hkdf.HkdfSha384.prk_len];
        },
    };
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var group_storage: [1]NamedGroup = undefined;
    const hybrid_groups: []const NamedGroup = if (hybrid_group) |group| blk: {
        group_storage[0] = group;
        break :blk &group_storage;
    } else &.{};

    var client_keypairs: KeyPairs = try .init(.generate());
    if (hybrid_group == .secp384r1_mlkem1024) client_keypairs.p384 = try .generate();
    var client_config: ClientHandshake.Config = .{
        .keypairs = client_keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    };
    client_config.hybrid = .{
        .supported_groups = hybrid_groups,
        .initial_key_share = switch (path) {
            .direct => hybrid_group,
            .hello_retry_request => null,
        },
    };
    var client: ClientHandshake = .init(client_config);
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;

    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, cipher_suite, null);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(psk);
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, false);
    client.completeWrite();
    const parsed_ch1 = try client_hello.parse(ch_record[frame.header_len..], .{});
    const offered_ticket_age = try firstObfuscatedTicketAge(parsed_ch1);
    try testing.expectEqual(ticket.ticket_age_add, offered_ticket_age);

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        cipher_suite: CipherSuite,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return PskEntry.init(self.psk, self.cipher_suite);
            return null;
        }
    };
    var lookup_ctx: Lookup = .{
        .psk = psk,
        .identity = &identity,
        .cipher_suite = cipher_suite,
    };

    var server_keypairs: KeyPairs = try .init(.generate());
    if (hybrid_group == .secp384r1_mlkem1024) server_keypairs.p384 = try .generate();
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .hybrid_groups = hybrid_groups,
        },
        .{
            .keypairs = server_keypairs,
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supportSuites(&.{cipher_suite});
    try testing.expect(server.selected_psk == null);

    var server_out: [4096]u8 = undefined;
    const first_server_record = try server.acceptClientHello(ch_record, &server_out);
    const sh_record = switch (path) {
        .direct => first_server_record,
        .hello_retry_request => blk: {
            try testing.expect(server.selected_psk == null);
            var hrr_record: [4096]u8 = undefined;
            @memcpy(hrr_record[0..first_server_record.len], first_server_record);
            const event = try client.handleRecord(
                hrr_record[0..first_server_record.len],
                &client_out,
            );
            const ch2_record = switch (event) {
                .write => |record| record,
                else => return error.UnexpectedEvent,
            };
            client.completeWrite();
            const parsed_ch2 = try client_hello.parse(ch2_record[frame.header_len..], .{});
            try testing.expect(parsed_ch2.psk_ext != null);
            try testing.expectEqual(offered_ticket_age, try firstObfuscatedTicketAge(parsed_ch2));
            try testing.expect(!parsed_ch2.offered_early_data);
            break :blk try server.acceptClientHello(ch2_record, &server_out);
        },
    };
    try testing.expect(server.selected_psk != null);
    try testing.expectEqual(@as(u16, 0), server.selected_psk_index);
    if (hybrid_group) |group| try testing.expectEqual(group, server.negotiated_group);

    try client.processServerHello(sh_record[frame.header_len..]);
    try testing.expect(client.server_selected_psk);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const ev = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(server.isConnected());

    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
    const server_app = try server.sendApplicationData("pong", &server_out);
    var server_app_mut: [128]u8 = undefined;
    @memcpy(server_app_mut[0..server_app.len], server_app);
    const app_ev = try client.handleRecord(server_app_mut[0..server_app.len], &client_out);
    try testing.expectEqualStrings("pong", app_ev.application_data);
}

// RFC 8446 §4.1.3, §2.2 — PSK fast-path authentication gate. A client that
// offered a resumption ticket but whose server did NOT select it gets pure-
// DHE handshake keys and must receive a full authenticated flight
// (Certificate + CertificateVerify + Finished). The bare-Finished fast path
// (no cert) is only legal when the server actually selected the PSK.
// Regression for the server-authentication-bypass found by the Glasswing H4
// hunt: the old guard checked `offered_psk` (client offered) instead of
// `server_selected_psk` (server selected), letting an active MITM forge a
// bare Finished and skip server authentication entirely.
test "PSK fast-path rejects bare Finished when server did NOT select PSK" {
    const psk_bytes: [32]u8 = @splat(0x42);
    const identity_bytes = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, null);
    ticket.identity.appendSliceAssumeCapacity(&identity_bytes);
    ticket.psk.appendSliceAssumeCapacity(&psk_bytes);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, false);
    client.completeWrite();

    // Server with NO psk_lookup: it ignores the PSK offer, selects no identity,
    // and does a full ephemeral (EC)DHE handshake. This models both a benign
    // server that declined resumption and an active MITM without the PSK.
    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try client.processServerHello(sh_record[frame.header_len..]);

    // The server did NOT select the PSK.
    try testing.expect(!client.server_selected_psk);
    try testing.expect(client.offered_psk != null); // client offered, but...

    // Empty EncryptedExtensions handshake plaintext (as processHandshakeRecord
    // would feed after record decryption).
    const empty_ee = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    try client.processFlight(&empty_ee, client.policy);
    try testing.expectEqual(ClientHandshake.State.wait_cert_or_cr, client.state);

    // A bare Finished must be rejected — the server must send a full
    // authenticated flight since it declined the PSK.
    const bad_finished: [4 + 32]u8 = .{ 0x14, 0x00, 0x00, 0x20 } ++ @as([32]u8, @splat(0xaa));
    try testing.expectError(
        error.UnexpectedMessage,
        client.processFlight(&bad_finished, client.policy),
    );
    try testing.expectEqual(ClientHandshake.State.wait_cert_or_cr, client.state);
    try testing.expectEqual(@as(usize, 0), client.leaf_pub_key.len);
}

// RFC 8446 §4.2.10, §7.1 — in-memory 0-RTT: the client offers early_data
// with a PSK and sends 0-RTT data encrypted under the client_early_traffic_
// secret; the server decrypts it with the early traffic key, then the handshake
// completes normally. Exercises the early traffic key derivation + record flow.
test "in-memory 0-RTT early data is decrypted by the server" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();

    // Send 0-RTT data encrypted under the early traffic key.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return .{
                    .psk = self.psk,
                    .cipher_suite = .aes_128_gcm_sha256,
                    .max_early_data_size = 16384,
                    .alpn = null,
                };
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.selected_psk != null);
    try testing.expect(server.early_rx != null);

    // The server decrypts the 0-RTT data with the early traffic key.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    const early_ev = try server.handleRecord(early_rx_buf[0..early_record.len], &server_out);
    try testing.expectEqualStrings("hello 0-rtt", early_ev.application_data);

    // The server sends its flight (EE + Finished for PSK resumption).
    // Process the ServerHello via handleRecord (plaintext handshake record).
    const sh_ev = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    _ = sh_ev; // ServerHello is processed, handshake keys installed.

    // Send the authenticated flight.
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_flight_ev = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (client_flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    // RFC 8446 §4.5 — the client sends EndOfEarlyData (under early_tx) then
    // Finished (under handshake tx) as two coalesced records. Feed them to
    // the server one at a time via handleRecord so the server routes the
    // EndOfEarlyData through early_rx and the Finished through the handshake
    // key.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    var feed_pos: usize = 0;
    // First record: EndOfEarlyData (encrypted under early traffic key).
    {
        const hdr = try frame.parseHeader(client_out_mut[feed_pos..]);
        const rec_len = frame.header_len + hdr.length();
        const eoe_ev = try server.handleRecord(
            client_out_mut[feed_pos..][0..rec_len],
            &server_out,
        );
        try testing.expectEqual(ServerHandshake.Event.none, eoe_ev);
        feed_pos += rec_len;
    }
    // Second record: client Finished (encrypted under handshake traffic key).
    {
        const hdr = try frame.parseHeader(client_out_mut[feed_pos..]);
        const rec_len = frame.header_len + hdr.length();
        const fin_ev = try server.handleRecord(
            client_out_mut[feed_pos..][0..rec_len],
            &server_out,
        );
        try testing.expectEqual(ServerHandshake.Event.none, fin_ev);
        feed_pos += rec_len;
    }
    try testing.expect(feed_pos == client_finished.len);
    try testing.expect(server.isConnected());
    try testing.expect(server.end_of_early_data_received);
    // RFC 8446 §7.1 — the early receive key is cryptographically dead after
    // EndOfEarlyData; it must be dropped at the key-change boundary.
    try testing.expect(server.early_rx == null);

    // Post-handshake app data round-trip.
    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
}

// RFC 8446 §4.2.10, §4.5, §5.2 — accepted early-data authentication failures
// require bad_record_mac. Authenticated malformed EndOfEarlyData stays unexpected_message.
test "0-RTT: accepted early data distinguishes authentication and handshake errors" {
    const Lookup = struct {
        fn lookup(_: *anyopaque, identity: []const u8) ?PskEntry {
            if (!mem.eql(u8, identity, "early-ticket")) return null;
            return .{
                .psk = &(@as([32]u8, @splat(0x42))),
                .cipher_suite = .aes_128_gcm_sha256,
                .max_early_data_size = 1024,
                .alpn = null,
            };
        }
    };
    const Fault = enum { corrupt_tag, malformed_handshake };
    for ([_]Fault{ .corrupt_tag, .malformed_handshake }) |fault| {
        var client: ClientHandshake = .init(.{
            .keypairs = try .init(.generate()),
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
        });
        defer client.deinit();
        client.policy.insecure_no_chain_anchor = true;
        var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 1024);
        ticket.identity.appendSliceAssumeCapacity("early-ticket");
        ticket.psk.appendSliceAssumeCapacity(&(@as([32]u8, @splat(0x42))));
        var client_out: [4096]u8 = undefined;
        const ch = try client.startWithPsk(&ticket, &client_out, true);
        client.completeWrite();
        var context: u8 = 0;
        var server: ServerHandshake = .init(
            .{
                .psk_lookup = .{ .context = &context, .lookup = Lookup.lookup },
            },
            .{
                .keypairs = try .init(.generate()),
                .random = .zero,
            },
        );
        defer server.deinit();
        var server_out: [4096]u8 = undefined;
        const sh = try server.acceptClientHello(ch, &server_out);
        server.completeWrite();
        try testing.expect(server.early_rx != null);
        _ = try client.handleRecord(server_out[0..sh.len], &client_out);
        var wire_buf: [128]u8 = undefined;
        const wire = switch (fault) {
            .corrupt_tag => try client.sendEarlyData("early payload", &wire_buf),
            .malformed_handshake => try client.early_tx.?.encrypt(
                .handshake,
                &.{ @backingInt(HandshakeType.end_of_early_data), 0, 0, 1 },
                &wire_buf,
            ),
        };
        client.completeWrite();
        if (fault == .corrupt_tag) wire_buf[wire.len - 1] ^= 1;
        var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
        defer signer.deinit();
        var plaintext: [4096]u8 = undefined;
        const flight = try server.sendAuthenticatedFlight(
            &.{serverEcdsaCertDer()},
            signer.signer(),
            &plaintext,
            &server_out,
        );
        server.completeWrite();
        _ = try client.handleRecord(server_out[0..flight.len], &client_out);
        try testing.expect(client.server_accepted_early_data);
        const failure = if (server.handleRecord(wire_buf[0..wire.len], &server_out)) |_|
            return error.ExpectedFailure
        else |err|
            err;
        const description: alert.Description = switch (fault) {
            .corrupt_tag => .bad_record_mac,
            .malformed_handshake => .unexpected_message,
        };
        try testing.expectEqual(description, alert.alertForError(failure).?);
        try testing.expectEqual(switch (fault) {
            .corrupt_tag => error.AuthenticationFailed,
            .malformed_handshake => error.UnexpectedMessage,
        }, failure);
    }
}

// RFC 8446 §4.2.10 — server rejects 0-RTT early data exceeding
// max_early_data_size with unexpected_message.
test "0-RTT: server rejects early data exceeding max_early_data_size" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 10);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return .{
                    .psk = self.psk,
                    .cipher_suite = .aes_128_gcm_sha256,
                    .max_early_data_size = 10,
                    .alpn = null,
                };
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_rx != null);

    // Send 20 bytes of early data, exceeding the 10-byte limit.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("01234567890123456789", &early_buf);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(early_rx_buf[0..early_record.len], &early_rx_buf),
    );
}

// RFC 8446 §4.2.10 — max_early_data_size is an absolute byte limit even when
// the configured limit is maxInt(u32); accounting must not saturate and accept
// bytes beyond the remaining budget.
test "0-RTT: max u32 early-data limit rejects bytes beyond remaining budget" {
    const key: aead.Aes128GcmKey = .zero;
    const iv: aead.Iv = .zero;

    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    server.state = .wait_client_finished;
    server.early_rx = try .init(.{ .aes_128_gcm_sha256 = key }, iv);
    // This synthetic state initializes only early_rx, not handshake rx/tx.
    defer server.early_rx.?.deinit();
    defer server.keypairs.secureZero();
    server.early_data_limit = std.math.maxInt(u32);
    server.early_data_received = std.math.maxInt(u32) - 1;

    var client_early_tx: RecordLayer = try .init(.{ .aes_128_gcm_sha256 = key }, iv);
    defer client_early_tx.deinit();

    var wire_buf: [max_out_len]u8 = undefined;
    const wire = try client_early_tx.encrypt(.application_data, "xx", &wire_buf);
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, server.handleRecord(wire, &out));
    try testing.expectEqual(std.math.maxInt(u32) - 1, server.early_data_received);
}

// RFC 8446 §4.2.10 — when no PSK is selected (psk_lookup returns null),
// early_rx is not installed and the server declines the early_data offer.
// 0-RTT records already in flight fail deprotection under the handshake
// traffic key; the server skips them (bounded) until the first record
// deprotects successfully, so the ordinary 1-RTT handshake still completes.
test "0-RTT: no PSK selected means early data is skipped and 1-RTT completes" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();

    // Server with a PSK lookup that never matches — no PSK selected.
    const NoMatch = struct {
        fn l(_: *anyopaque, _: []const u8) ?PskEntry {
            return null;
        }
    };
    var no_match: NoMatch = .{};
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &no_match, .lookup = NoMatch.l },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.selected_psk == null);
    // The offer was declined with records already in flight: skip mode on.
    try testing.expect(server.early_data_skip == .trial_decrypt);

    // Send 0-RTT data — the server holds no early key, so the record fails
    // deprotection under the handshake key and is discarded, not aborted.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
    // The failed trial counts its wire payload and advances nothing: the
    // handshake-key receive sequence stays at 0 for the real second flight.
    try testing.expectEqual(
        @as(u32, @intCast(early_record.len - frame.header_len)),
        server.early_data_skip_bytes,
    );
    try testing.expectEqual(@as(u64, 0), server.rx.seq);
    try testing.expect(server.early_data_skip == .trial_decrypt);

    // The client processes the ServerHello and the authenticated flight,
    // then emits its Finished under the handshake traffic key.
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_flight_ev = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (client_flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    // The first record that deprotects under the handshake key is the start
    // of the client's second flight: the Finished verifies and the server
    // completes the 1-RTT handshake despite the skipped early record.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(client_out_mut[0..client_finished.len], &server_out),
    );
    try testing.expect(server.isConnected());
    // Skip mode ended for good at the first successful deprotection.
    try testing.expect(server.early_data_skip == .off);
}

// RFC 8446 §4.2.10 — a ClientHello that fails after PSK selection must not
// leave its credential or 0-RTT key behind (#160): processClientHelloMessage
// is transactional, so a following plain ClientHello negotiates purely from
// its own contents.
test "0-RTT: failed ClientHello after PSK selection resets negotiation state" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client1: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client1.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    // An all-zero share fails after PSK selection and early-key installation.
    if (comptime root.capabilities.supportsGroup(.client, .x25519)) {
        client1.keypairs.x25519.public_key = .zero;
    } else {
        client1.keypairs.p256.public_key = .zero;
        client1.keypairs.p256.public_key.data[0] = 0x04;
    }
    var client1_out: [4096]u8 = undefined;
    const ch1_record = try client1.startWithPsk(&ticket, &client1_out, true);
    client1.completeWrite();

    // 0-RTT record keyed under the failed attempt's early traffic key.
    var early_buf: [256]u8 = undefined;
    const early_record = try client1.sendEarlyData("hello 0-rtt", &early_buf);
    client1.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return .{
                    .psk = self.psk,
                    .cipher_suite = .aes_128_gcm_sha256,
                    .max_early_data_size = 16384,
                    .alpn = null,
                };
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;

    // CH1 fails late, after PSK selection and 0-RTT key installation.
    try testing.expectError(
        error.IdentityElement,
        server.acceptClientHello(ch1_record, &server_out),
    );
    // Transactional reset: no stale PSK, no live 0-RTT key, no stale limit.
    try testing.expect(server.selected_psk == null);
    try testing.expect(server.early_rx == null);
    try testing.expectEqual(@as(?u32, null), server.early_data_limit);
    try testing.expectEqual(.wait_ch, server.state);

    // A plain ClientHello2 without pre_shared_key negotiates from its own
    // contents: the ServerHello carries no pre_shared_key extension.
    var client2: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client2.deinit();
    client2.policy.insecure_no_chain_anchor = true;
    var client2_out: [4096]u8 = undefined;
    const ch2_record = try client2.start(&client2_out);
    client2.completeWrite();

    const sh_record = try server.acceptClientHello(ch2_record, &server_out);
    try testing.expect(server.selected_psk == null);
    try testing.expect(server.early_rx == null);
    const sh_header = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..sh_header.length()]);
    try testing.expectEqual(@as(?u16, null), sh.selected_identity);
    // A fresh client accepts the ServerHello: no unsolicited pre_shared_key.
    _ = try client2.handleRecord(server_out[0..sh_record.len], &client2_out);

    // The 0-RTT record keyed under the failed CH1 attempt is rejected, not
    // surfaced as application_data.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectError(
        error.AuthenticationFailed,
        server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
}

// RFC 8446 §4.2.10 — the server MUST NOT accept early data when the ticket's
// cipher suite differs from the negotiated suite, even within the same hash
// family (#161). The PSK is still accepted for resumption; the in-flight
// 0-RTT record is skipped by trial-deprotection.
test "0-RTT: ticket suite mismatch declines early data" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(
        0x262a6494,
        0,
        .chacha20_poly1305_sha256,
        16384,
    );
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return .{
                    .psk = self.psk,
                    .cipher_suite = .chacha20_poly1305_sha256,
                    .max_early_data_size = 16384,
                    .alpn = null,
                };
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    // The server no longer enables the ticket's suite: same hash family, so
    // the binder verifies and the PSK is selected, but the exact-suite
    // precondition of §4.2.10 fails. The old suite represents a ticket that
    // predates the current profile when ChaCha20-Poly1305 is unavailable.
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .supported_suites = &.{.aes_128_gcm_sha256},
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(.aes_128_gcm_sha256, server.suite);
    try testing.expect(server.selected_psk != null);
    try testing.expect(server.early_rx == null);
    try testing.expectEqual(@as(?u32, null), server.early_data_limit);
    try testing.expect(server.early_data_skip == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
}

// RFC 8446 §4.2.10 — the server MUST NOT accept early data when the ticket's
// ALPN differs from the selected ALPN (#161). The PSK is still accepted for
// resumption; the in-flight 0-RTT record is skipped.
test "0-RTT: ticket ALPN mismatch declines early data" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .alpn_protocols = &.{ "proto-a", "proto-b" },
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return .{
                    .psk = self.psk,
                    .cipher_suite = .aes_128_gcm_sha256,
                    .max_early_data_size = 16384,
                    .alpn = null,
                };
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    // Server preference selects proto-b; the ticket's proto-a does not match.
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .alpn_protocols = &.{"proto-b"},
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqualStrings("proto-b", server.selected_alpn.?);
    try testing.expect(server.selected_psk != null);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.early_data_skip == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
}

// RFC 8446 §4.2.10 — matching suite, matching ALPN, and first identity
// accept early data; the 0-RTT record decrypts (#161).
test "0-RTT: matching suite, ALPN, and first identity accept early data" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .alpn_protocols = &.{"proto-a"},
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return .{
                    .psk = self.psk,
                    .cipher_suite = .aes_128_gcm_sha256,
                    .max_early_data_size = 16384,
                    .alpn = "proto-a",
                };
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .alpn_protocols = &.{"proto-a"},
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.selected_psk != null);
    try testing.expectEqual(@as(u16, 0), server.selected_psk_index);
    try testing.expect(server.early_rx != null);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    const early_ev = try server.handleRecord(early_rx_buf[0..early_record.len], &server_out);
    try testing.expectEqualStrings("hello 0-rtt", early_ev.application_data);
}

/// Rebuild a single-identity ClientHello produced by
/// ClientHandshake.startWithPsk with `dummy_identity` prepended to the
/// identities vector, recomputing the real identity's binder over the
/// modified transcript (RFC 8446 §4.2.11.2). The dummy's binder is zeroes:
/// the lookup resolves no entry for it, so it is skipped unverified.
fn chWithPrependedPskIdentity(
    out: []u8,
    ch_msg: []const u8,
    dummy_identity: []const u8,
    psk: []const u8,
) ![]const u8 {
    const parsed = try client_hello.parse(ch_msg, .{});
    const psk_ext = parsed.psk_ext.?;
    var iter = try client_hello.PskOfferIter.init(psk_ext);
    const real = (try iter.next()).?;
    // The iterator skips ticket ages; zero is fine because the binder below
    // is recomputed over the modified message either way.

    // pre_shared_key is the last extension: the message ends with it, and
    // its 4-byte extension header precedes ext_data.
    const ext_start = (@intFromPtr(psk_ext.ptr) - @intFromPtr(ch_msg.ptr)) - 4;
    const identities_len = (2 + dummy_identity.len + 4) + (2 + real.identity.len + 4);
    const binders_len = (1 + 32) + (1 + 32);
    const ext_data_len = 2 + identities_len + 2 + binders_len;
    const new_len = ext_start + 4 + ext_data_len;
    if (out.len < new_len) return error.BufferTooShort;

    @memcpy(out[0..ext_start], ch_msg[0..ext_start]);
    var w: wiremod.Writer = .init(out[ext_start..new_len]);
    w.appendAssumeCapacity(u16, 0x0029); // ExtensionType.pre_shared_key
    w.appendAssumeCapacity(u16, @intCast(ext_data_len));
    w.appendAssumeCapacity(u16, @intCast(identities_len));
    w.appendAssumeCapacity(u16, @intCast(dummy_identity.len));
    w.appendSliceAssumeCapacity(dummy_identity);
    w.appendAssumeCapacity(u32, 0);
    w.appendAssumeCapacity(u16, @intCast(real.identity.len));
    w.appendSliceAssumeCapacity(real.identity);
    w.appendAssumeCapacity(u32, 0);
    w.appendAssumeCapacity(u16, @intCast(binders_len));
    w.appendAssumeCapacity(u8, 32);
    w.appendSliceAssumeCapacity(&@as([32]u8, @splat(0)));
    w.appendAssumeCapacity(u8, 32);
    const real_binder_pos = ext_start + w.end;
    w.appendSliceAssumeCapacity(&@as([32]u8, @splat(0)));

    // Patch the enclosing vector lengths: handshake body (u24) and the
    // extensions vector (u16), located by walking the fixed CH prefix.
    memx.writeInt(u24, out[1..][0..3], @intCast(new_len - 4));
    var pos: usize = 4 + 2 + 32;
    pos += 1 + out[pos]; // legacy_session_id
    pos += 2 + memx.readInt(u16, out[pos..][0..2]); // cipher_suites
    pos += 1 + out[pos]; // compression_methods
    const old_ext_list_len = memx.readInt(u16, out[pos..][0..2]);
    memx.writeInt(u16, out[pos..][0..2], @intCast(old_ext_list_len + new_len - ch_msg.len));

    // Recompute the real binder over the modified truncated ClientHello.
    const rebuilt = try client_hello.parse(out[0..new_len], .{});
    const H = hkdf.HkdfSha256;
    const early = H.pskEarlySecret(psk);
    const binder_key = H.resumptionBinderKey(early);
    const fin_key = H.finishedKey(.{ .data = binder_key.data });
    var transcript: Sha256 = .init(.{});
    transcript.update(out[0..rebuilt.binders_offset]);
    const digest = transcript.peek();
    var th: H.TranscriptHash = undefined;
    @memcpy(th.data[0..], digest[0..]);
    const binder = H.binder(fin_key, &th);
    @memcpy(out[real_binder_pos..][0..32], &binder);
    return out[0..new_len];
}

// RFC 8446 §4.2.10 — the server MUST NOT accept early data unless it selected
// the first offered PSK identity (#161). The first identity resolves to no
// lookup entry, so the second is selected; the offer is declined and the
// in-flight 0-RTT record is skipped.
test "0-RTT: selected identity index above zero declines early data" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    // Prepend an unknown identity so the real one is selected at index 1.
    var ch_buf: [4096]u8 = undefined;
    const ch_msg = try chWithPrependedPskIdentity(
        &ch_buf,
        ch_record[frame.header_len..],
        "unknown-ticket",
        &psk.data,
    );
    var ch2_record: [4096]u8 = undefined;
    const ch2_header: frame.Header = .init(.handshake, @intCast(ch_msg.len));
    ch2_header.write(ch2_record[0..frame.header_len]);
    @memcpy(ch2_record[frame.header_len..][0..ch_msg.len], ch_msg);

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return .{
                    .psk = self.psk,
                    .cipher_suite = .aes_128_gcm_sha256,
                    .max_early_data_size = 16384,
                    .alpn = null,
                };
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch2_record[0 .. frame.header_len + ch_msg.len], &server_out);
    try testing.expect(server.selected_psk != null);
    try testing.expectEqual(@as(u16, 1), server.selected_psk_index);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.early_data_skip == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
}

// RFC 8446 §4.2.10 — ordinary policy decline: the PSK is selected but its
// ticket entry permits no early data, so early_rx is never installed while
// the client (whose own ticket copy advertised 0-RTT) already has records in
// flight under the early traffic key. The server skips each one by
// trial-deprotection with the handshake key and the 1-RTT resumption
// handshake completes. The two failed trials prove the receive sequence and
// AEAD context survive discarded records: the real Finished still
// deprotects at sequence 0.
test "0-RTT: declined early records in flight are skipped and 1-RTT completes" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    // The client's ticket copy permits 0-RTT, so it offers early_data and
    // installs early_tx; the server's lookup entry has max_early_data_size
    // null, so the offer is declined.
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();
    try testing.expect(client.early_tx != null);

    // Two 0-RTT records are already in flight when the decline happens.
    var early_buf: [256]u8 = undefined;
    const early_one = try client.sendEarlyData("early one", &early_buf);
    client.completeWrite();
    var early_two_buf: [256]u8 = undefined;
    const early_two = try client.sendEarlyData("early two", &early_two_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return PskEntry.init(self.psk, .aes_128_gcm_sha256);
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.selected_psk != null);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.early_data_skip == .trial_decrypt);

    // Both early records fail handshake-key deprotection and are discarded.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_one.len], early_one);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_one.len], &server_out),
    );
    @memcpy(early_rx_buf[0..early_two.len], early_two);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_two.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, @intCast(early_one.len + early_two.len - 2 * frame.header_len)),
        server.early_data_skip_bytes,
    );
    try testing.expectEqual(@as(u64, 0), server.rx.seq);

    // Server flight: EE without early_data + Finished (PSK resumption).
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_flight_ev = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (client_flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());
    // The client saw the decline and cleared its early key.
    try testing.expect(client.early_tx == null);
    try testing.expect(!client.server_accepted_early_data);

    // The Finished is the first handshake-key record: it deprotects at
    // sequence 0 (both trials left the counter alone) and completes the
    // handshake with no EndOfEarlyData expected.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(client_out_mut[0..client_finished.len], &server_out),
    );
    try testing.expect(server.isConnected());
    try testing.expect(server.early_data_skip == .off);
    try testing.expect(!server.end_of_early_data_received);

    // Post-handshake application data round-trips on the 1-RTT keys.
    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
}

// RFC 8446 §4.2.10 — a server that requires fresh client authentication
// declines the PSK (no early key is installed) and runs the full certificate
// handshake. The client's already-in-flight 0-RTT record is skipped and the
// authenticated 1-RTT flight (client Certificate + CertificateVerify +
// Finished) completes normally.
test "0-RTT: required client auth declines PSK, skips early data, completes 1-RTT" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "client-auth-ticket";
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = "ztls.server.test",
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var client_signer = try signature.PrivateKey.fromP256Scalar(clientEcdsaScalar()[0..32]);
    defer client_signer.deinit();
    client.setCredentials(&.{clientEcdsaCertDer()}, client_signer.signer());
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();

    // 0-RTT record already in flight when the server declines the PSK.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Context = struct {
            identity: []const u8,
            psk: []const u8,
        };
        fn lookup(context: *anyopaque, offered_identity: []const u8) ?PskEntry {
            const ctx: *Context = @ptrCast(@alignCast(context));
            if (!mem.eql(u8, offered_identity, ctx.identity)) return null;
            return PskEntry.init(ctx.psk, .aes_128_gcm_sha256);
        }
    };
    var lookup_context: Lookup.Context = .{ .identity = identity, .psk = &psk };
    var client_cert_storage: [1024]u8 = undefined;
    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_context, .lookup = Lookup.lookup },
            .client_auth = .required,
            .insecure_no_client_chain_anchor = true,
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
            .client_cert_buffer = &client_cert_storage,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    // The required-auth policy declined the PSK: no resumption, no early key,
    // skip mode armed for the in-flight 0-RTT record.
    try testing.expect(server.selected_psk == null);
    try testing.expect(server.early_rx == null);
    try testing.expect(server.early_data_skip == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
    try testing.expectEqual(@as(u64, 0), server.rx.seq);

    // Full certificate-authenticated server flight (with CertificateRequest).
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var server_signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer server_signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        server_signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_flight = switch (client_event) {
        .write => |write| write,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();

    // The client flight record (Certificate + CertificateVerify + Finished
    // under the handshake key) deprotects, ends skip mode, and completes the
    // authenticated 1-RTT handshake.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_flight.len], client_out[0..client_flight.len]);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(client_out_mut[0..client_flight.len], &server_out),
    );
    try testing.expect(server.isConnected());
    try testing.expect(!server.isResumed());
    try testing.expect(server.clientCertificate() != null);
    try testing.expect(server.early_data_skip == .off);
}

// RFC 8446 §4.2.10 — the decline-skip budget is bounded: records that fail
// handshake-key deprotection are discarded only up to the configured
// ciphertext-byte limit (inclusive); one byte beyond the remaining budget
// aborts the handshake instead of letting a peer stream undecryptable records
// forever. The abort maps to bad_record_mac (§5.2).
test "0-RTT: decline skip budget exhaustion aborts the handshake" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "budget-ticket";
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();

    var early_buf: [256]u8 = undefined;
    const early_one = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();
    var early_two_buf: [256]u8 = undefined;
    const early_two = try client.sendEarlyData("hello 0-rtt", &early_two_buf);
    client.completeWrite();
    // Budget sized to exactly one early record's wire payload: the first
    // record fits, the second does not.
    const skip_limit: u32 = @intCast(early_one.len - frame.header_len);

    // Server with no PSK lookup: the offer is declined with no early key.
    var server: ServerHandshake = .init(
        .{
            .early_data_skip_limit = skip_limit,
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_data_skip == .trial_decrypt);

    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_one.len], early_one);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_one.len], &server_out),
    );
    try testing.expectEqual(skip_limit, server.early_data_skip_bytes);

    // Second record: same wire payload, zero budget remaining.
    @memcpy(early_rx_buf[0..early_two.len], early_two);
    try testing.expectError(
        error.EarlyDataSkipLimitExceeded,
        server.handleRecord(early_rx_buf[0..early_two.len], &server_out),
    );
    // The aborted record is not counted and the sequence never moved.
    try testing.expectEqual(skip_limit, server.early_data_skip_bytes);
    try testing.expectEqual(@as(u64, 0), server.rx.seq);
}

// RFC 8446 §4.2.10 — the skip window ends at the first record that
// deprotects under the handshake key; after that, corrupted records are
// ordinary §5.2 authentication failures again, not silently skipped early
// data. A partial handshake message opens the flight (fragment reassembly
// pending), then a corrupted follow-up record must abort.
test "0-RTT: corrupted record after the skip window aborts" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "skip-window-ticket";
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();

    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    // Server with no PSK lookup: declined, no early key, skip mode armed.
    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_data_skip == .trial_decrypt);

    // The 0-RTT record is skipped.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );

    // The client processes the ServerHello; snapshot its handshake traffic
    // key so the test can craft second-flight records record-by-record.
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var client_hs_tx = try client.tx.clone();
    defer client_hs_tx.deinit();

    // First flight record: a partial Certificate handshake message (4-byte
    // header declaring 100 body bytes plus the first 10). It deprotects, ends
    // skip mode, and parks in the fragment reassembly buffer.
    const partial = [_]u8{
        @backingInt(HandshakeType.certificate),
        0,
        0,
        100,
    } ++ @as([10]u8, @splat(0xaa));
    var frag_buf: [256]u8 = undefined;
    const frag_record = try client_hs_tx.encrypt(.handshake, &partial, &frag_buf);
    var frag_rx_buf: [256]u8 = undefined;
    @memcpy(frag_rx_buf[0..frag_record.len], frag_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(frag_rx_buf[0..frag_record.len], &server_out),
    );
    try testing.expect(server.early_data_skip == .off);
    try testing.expectEqual(partial.len, server.fin_frag.len);
    const skipped_before: u32 = server.early_data_skip_bytes;

    // Second flight record, corrupted: an authentication failure past the
    // skip window aborts and drops the pending fragment instead of being
    // discarded as early data.
    var rest_buf: [256]u8 = undefined;
    const rest_record = try client_hs_tx.encrypt(
        .handshake,
        &(@as([90]u8, @splat(0xbb))),
        &rest_buf,
    );
    rest_buf[frame.header_len] ^= 0xff;
    try testing.expectError(
        error.AuthenticationFailed,
        server.handleRecord(rest_buf[0..rest_record.len], &server_out),
    );
    try testing.expectEqual(@as(usize, 0), server.fin_frag.len);
    // The drop wiped what the fragment held: deinit clears only the used
    // span, so every reset must leave zeroes behind.
    try testing.expect(mem.allEqual(u8, server.fin_frag.buffer[0..partial.len], 0));
    try testing.expectEqual(skipped_before, server.early_data_skip_bytes);
}

// RFC 8446 §4.2.10 — HelloRetryRequest decline: a client whose ClientHello1
// offered early_data may already have 0-RTT records in flight when the
// server answers with HRR. The server holds no key that can deprotect them,
// so it skips records with an outer content type of application_data while
// ClientHello2 is pending, and the retry handshake completes normally.
test "0-RTT: HRR decline skips in-flight early data and the retry handshake completes" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var group_storage = [1]NamedGroup{group};
    const hybrid_groups: []const NamedGroup = &group_storage;

    const master: hkdf.HkdfSha256.Prk = .init(@splat(0x7d));
    const psk = hkdf.HkdfSha256.resumptionPsk(master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = hybrid_groups, .initial_key_share = null },
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();
    try testing.expect(client.early_tx != null);

    // 0-RTT record already in flight when the HRR is sent.
    var early_buf: [256]u8 = undefined;
    const early_record = try client.sendEarlyData("hello 0-rtt", &early_buf);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return PskEntry.init(self.psk, .aes_128_gcm_sha256);
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
            .hybrid_groups = hybrid_groups,
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    server.supportSuites(&.{.aes_128_gcm_sha256});
    var server_out: [4096]u8 = undefined;
    const hrr_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expectEqual(.wait_ch, server.state);
    // The HRR declined the early_data offer with records in flight: the
    // outer-content-type skip window is armed while ClientHello2 is pending.
    try testing.expect(server.early_data_skip == .await_client_hello2);

    // The in-flight 0-RTT record arrives while ClientHello2 is pending: it is
    // skipped by outer content type, never decrypted.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, @intCast(early_record.len - frame.header_len)),
        server.early_data_skip_bytes,
    );

    // The client consumes the HRR, invalidates its early key (§4.1.4), and
    // emits ClientHello2 without early_data.
    var hrr_rx: [4096]u8 = undefined;
    @memcpy(hrr_rx[0..hrr_record.len], hrr_record);
    const ch2_event = try client.handleRecord(hrr_rx[0..hrr_record.len], &client_out);
    const ch2_record = switch (ch2_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.early_tx == null);
    const parsed_ch2 = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expect(!parsed_ch2.offered_early_data);

    // ClientHello2 is accepted: the PSK is re-selected over the retry
    // transcript and the skip window is closed for good.
    const sh_record = try server.acceptClientHello(ch2_record, &server_out);
    try testing.expect(server.selected_psk != null);
    try testing.expectEqual(.wait_client_finished, server.state);
    try testing.expect(server.early_data_skip == .off);
    try testing.expectEqual(@as(u32, 0), server.early_data_skip_bytes);

    // The resumption handshake completes despite the skipped early record.
    try client.processServerHello(sh_record[frame.header_len..]);
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const flight_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (flight_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try server.processClientFinished(client_out_mut[0..client_finished.len]);
    try testing.expect(server.isConnected());

    // Application-data round trip under the post-retry keys.
    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
}

// RFC 8446 §4.2.10, §5.2 — the decline-skip budget must cover one full
// maximum-size early-data record: 2^14 plaintext + 1 inner content-type
// byte + 16 AEAD tag bytes = 16401 wire payload bytes.
test "0-RTT: default decline-skip budget covers a full max-size early record" {
    const psk: [32]u8 = @splat(0x42);
    const identity = "max-size-ticket";
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(identity);
    ticket.psk.appendSliceAssumeCapacity(&psk);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();

    // A full maximum-size 0-RTT record is already in flight when the
    // server (no psk_lookup: offer declined) responds.
    var early_plain: [frame.max_plaintext_len]u8 = @splat(0xaa);
    var early_buf: [max_out_len]u8 = undefined;
    const early_record = try client.sendEarlyData(&early_plain, &early_buf);
    client.completeWrite();
    try testing.expectEqual(
        @as(usize, frame.header_len + frame.max_plaintext_len + 1 + 16),
        early_record.len,
    );

    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_rx == null);

    // The max-size record fits inside the default budget and is skipped.
    var early_rx_buf: [max_out_len]u8 = undefined;
    @memcpy(early_rx_buf[0..early_record.len], early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..early_record.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, frame.max_plaintext_len + 1 + 16),
        server.early_data_skip_bytes,
    );

    // The 1-RTT handshake still completes after the skipped record.
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const flight_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (flight_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try server.processClientFinished(client_out_mut[0..client_finished.len]);
    try testing.expect(server.isConnected());
}

const hrr_decline_identity = [_]u8{ 0x3a, 0x5e, 0x11, 0x97, 0x64, 0x2f };
const hrr_decline_psk: [32]u8 = @splat(0x5c);

const HrrDeclineSetup = struct {
    /// One in-flight 0-RTT record from the client (borrows `early_buf`).
    early_record: []const u8,
    /// The HelloRetryRequest record the server emitted (borrows `hrr_buf`).
    hrr_record: []const u8,
};

/// RFC 8446 §4.2.10 — drive a ClientHello1 that offers early_data into a
/// HelloRetryRequest decline. The engines must already be configured as a
/// hybrid-HRR pair (the client advertises `groups` without an initial
/// key_share, the server lists the same group) with no server psk_lookup, so
/// the offer is declined outright and the server answers with HRR. Afterwards
/// the server waits for ClientHello2 with the early-data skip window armed.
fn setupHrrEarlyDataDecline(
    ticket: *ClientHandshake.SessionTicket,
    client: *ClientHandshake,
    server: *ServerHandshake,
    client_out: []u8,
    server_out: []u8,
    early_buf: []u8,
    hrr_buf: []u8,
) !HrrDeclineSetup {
    // The client borrows this storage through ClientHello2 and Finished.
    ticket.* = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&hrr_decline_identity);
    ticket.psk.appendSliceAssumeCapacity(&hrr_decline_psk);
    const ch_record = try client.startWithPsk(ticket, client_out, true);
    client.completeWrite();
    const early_record = try client.sendEarlyData("hello 0-rtt", early_buf);
    client.completeWrite();
    const hrr_record = try server.acceptClientHello(ch_record, server_out);
    @memcpy(hrr_buf[0..hrr_record.len], hrr_record);
    return .{
        .early_record = early_buf[0..early_record.len],
        .hrr_record = hrr_buf[0..hrr_record.len],
    };
}

// RFC 8446 §4.2.10 — the HRR decline-skip budget is bounded exactly like the
// 1-RTT path: outer application_data records are discarded only up to the
// configured wire-byte budget (inclusive), and the first record that does
// not fit aborts with EarlyDataSkipLimitExceeded (bad_record_mac) instead of
// letting a peer stream undecryptable records forever.
test "0-RTT: HRR decline skip budget exhaustion aborts the handshake" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var group_storage = [1]NamedGroup{group};
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &group_storage, .initial_key_share = null },
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    // Budget sized to exactly one "hello 0-rtt" record's wire payload:
    // plaintext + inner content type + AEAD tag.
    const skip_limit: u32 = @intCast("hello 0-rtt".len + 1 + aead.tag_len);
    var server: ServerHandshake = .init(
        .{
            .hybrid_groups = &group_storage,
            .early_data_skip_limit = skip_limit,
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var early_buf: [256]u8 = undefined;
    var hrr_buf: [4096]u8 = undefined;
    var ticket: ClientHandshake.SessionTicket = undefined;
    const setup = try setupHrrEarlyDataDecline(
        &ticket,
        &client,
        &server,
        &client_out,
        &server_out,
        &early_buf,
        &hrr_buf,
    );
    try testing.expect(server.early_data_skip == .await_client_hello2);

    // The first record fits the budget exactly (inclusive boundary).
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..setup.early_record.len], setup.early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..setup.early_record.len], &server_out),
    );
    try testing.expectEqual(skip_limit, server.early_data_skip_bytes);

    // A second same-size record does not: the window is exhausted.
    var early_two_buf: [256]u8 = undefined;
    const early_two = try client.sendEarlyData("hello 0-rtt", &early_two_buf);
    client.completeWrite();
    @memcpy(early_rx_buf[0..early_two.len], early_two);
    try testing.expectError(
        error.EarlyDataSkipLimitExceeded,
        server.handleRecord(early_rx_buf[0..early_two.len], &server_out),
    );
    // The aborted record is not counted.
    try testing.expectEqual(skip_limit, server.early_data_skip_bytes);
}

// RFC 8446 §4.2.10, §5.2 — while the HRR skip window is open, an outer
// application_data record whose payload cannot be an encrypted TLS 1.3
// record (zero length, or one AEAD tag or less) is malformed input, not
// skippable early data: it aborts with RecordTooShort, consumes no budget,
// and does not close the window, so a zero-length record stream cannot burn
// skips (or force a window exit) for free.
test "0-RTT: HRR decline skip rejects malformed application_data records" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var group_storage = [1]NamedGroup{group};
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &group_storage, .initial_key_share = null },
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var server: ServerHandshake = .init(
        .{
            .hybrid_groups = &group_storage,
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var early_buf: [256]u8 = undefined;
    var hrr_buf: [4096]u8 = undefined;
    var ticket: ClientHandshake.SessionTicket = undefined;
    const setup = try setupHrrEarlyDataDecline(
        &ticket,
        &client,
        &server,
        &client_out,
        &server_out,
        &early_buf,
        &hrr_buf,
    );

    // Zero-length application_data: five header bytes, no payload.
    var zero_len = [_]u8{
        @backingInt(frame.ContentType.application_data),
        0x03,
        0x03,
        0x00,
        0x00,
    };
    try testing.expectError(error.RecordTooShort, server.handleRecord(&zero_len, &server_out));

    // Tag-only payload: 16 bytes cannot hold an AEAD tag plus the inner
    // content-type byte a valid encrypted record needs.
    const tag_zeros: [aead.tag_len]u8 = @splat(0);
    var tag_only = [_]u8{
        @backingInt(frame.ContentType.application_data),
        0x03,
        0x03,
        0x00,
        aead.tag_len,
    } ++ tag_zeros;
    try testing.expectError(error.RecordTooShort, server.handleRecord(&tag_only, &server_out));

    // Neither malformed record consumed budget nor closed the window: the
    // real early record is still skipped afterwards.
    try testing.expectEqual(@as(u32, 0), server.early_data_skip_bytes);
    try testing.expect(server.early_data_skip == .await_client_hello2);
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..setup.early_record.len], setup.early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..setup.early_record.len], &server_out),
    );
    try testing.expectEqual(
        @as(u32, @intCast(setup.early_record.len - frame.header_len)),
        server.early_data_skip_bytes,
    );
}

// RFC 8446 §4.2.10 — ClientHello2 closes the HRR skip window for good:
// afterwards application_data is no longer skippable early data, and a record
// that fails deprotection under the handshake key is an ordinary §5.2
// authentication failure.
test "0-RTT: HRR skip window closes at ClientHello2" {
    const group = firstSupportedHrrTriggerGroup() orelse return error.SkipZigTest;
    var group_storage = [1]NamedGroup{group};
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .hybrid = .{ .supported_groups = &group_storage, .initial_key_share = null },
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var server: ServerHandshake = .init(
        .{
            .hybrid_groups = &group_storage,
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    var early_buf: [256]u8 = undefined;
    var hrr_buf: [4096]u8 = undefined;
    var ticket: ClientHandshake.SessionTicket = undefined;
    const setup = try setupHrrEarlyDataDecline(
        &ticket,
        &client,
        &server,
        &client_out,
        &server_out,
        &early_buf,
        &hrr_buf,
    );

    // One early record is skipped while the window is open.
    var early_rx_buf: [256]u8 = undefined;
    @memcpy(early_rx_buf[0..setup.early_record.len], setup.early_record);
    try testing.expectEqual(
        ServerHandshake.Event.none,
        try server.handleRecord(early_rx_buf[0..setup.early_record.len], &server_out),
    );
    try testing.expect(server.early_data_skip == .await_client_hello2);

    // The client consumes the HRR and emits ClientHello2 (no early_data,
    // §4.1.2/§4.2.10).
    var hrr_rx: [4096]u8 = undefined;
    @memcpy(hrr_rx[0..setup.hrr_record.len], setup.hrr_record);
    const ch2_event = try client.handleRecord(hrr_rx[0..setup.hrr_record.len], &client_out);
    const ch2_record = switch (ch2_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    const parsed_ch2 = try client_hello.parse(ch2_record[frame.header_len..], .{});
    try testing.expect(!parsed_ch2.offered_early_data);

    // ClientHello2 closes the window and resets the accounting.
    _ = try server.acceptClientHello(ch2_record, &server_out);
    try testing.expectEqual(.wait_client_finished, server.state);
    try testing.expect(server.early_data_skip == .off);
    try testing.expectEqual(@as(u32, 0), server.early_data_skip_bytes);

    // A subsequent application_data record is not skipped: garbage fails
    // deprotection under the handshake key and aborts.
    var garbage_buf: [64]u8 = @splat(0xcc);
    const garbage_header: frame.Header = .init(.application_data, 29);
    garbage_header.write(garbage_buf[0..frame.header_len]);
    try testing.expectError(
        error.AuthenticationFailed,
        server.handleRecord(&garbage_buf, &server_out),
    );
    try testing.expectEqual(@as(u32, 0), server.early_data_skip_bytes);
}

// RFC 8446 §4.2.10, §4.5 — server declines 0-RTT (PSK selected but
// max_early_data_size=null so early_rx not installed). EE omits early_data.
// The client detects the absence, clears early_tx, and sends no EndOfEarlyData.
test "0-RTT: server declines, client sends no EndOfEarlyData" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    // Ticket has max_early_data_size so the client installs early_tx and
    // offers early_data. The server's PSK lookup will return
    // max_early_data_size=null, declining 0-RTT.
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();
    try testing.expect(client.early_tx != null);

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return PskEntry.init(self.psk, .aes_128_gcm_sha256);
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.selected_psk != null);
    try testing.expect(server.early_rx == null);

    // Process ServerHello on the client.
    _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);

    // Send the authenticated flight (EE without early_data + cert + CV + Fin).
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const client_flight_ev = try client.handleRecord(
        server_out[0..flight_record.len],
        &client_out,
    );
    const client_finished = switch (client_flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    // The client should have cleared early_tx (server declined 0-RTT).
    try testing.expect(client.early_tx == null);
    try testing.expect(!client.server_accepted_early_data);

    // The server should NOT expect EndOfEarlyData (early_rx was never
    // installed). Feed the client Finished directly — no EndOfEarlyData.
    var client_out_mut: [4096]u8 = undefined;
    @memcpy(client_out_mut[0..client_finished.len], client_out[0..client_finished.len]);
    try server.processClientFinished(client_out_mut[0..client_finished.len]);
    try testing.expect(server.isConnected());
    try testing.expect(!server.end_of_early_data_received);
}

// RFC 8446 §4.5 — servers MUST NOT send EndOfEarlyData. The client rejects
// a server-sent EndOfEarlyData with unexpected_message.
test "0-RTT: client rejects server-sent EndOfEarlyData" {
    // Construct a fake EE flight with an end_of_early_data message appended.
    // After EE is processed the client advances to wait_cert_or_cr, which
    // rejects any handshake type other than certificate/certificate_request/
    // finished (RFC 8446 §4.5: servers MUST NOT send EndOfEarlyData).
    var ee_buf: [256]u8 = undefined;
    const ee_msg = try encrypted_extensions.encode(&ee_buf, null, false);

    var flight_buf: [512]u8 = undefined;
    @memcpy(flight_buf[0..ee_msg.len], ee_msg);
    flight_buf[ee_msg.len] = @backingInt(HandshakeType.end_of_early_data);
    flight_buf[ee_msg.len + 1] = 0;
    flight_buf[ee_msg.len + 2] = 0;
    flight_buf[ee_msg.len + 3] = 0;
    const flight = flight_buf[0 .. ee_msg.len + 4];

    // Set up a client in wait_ee state via processFlight.
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var out: [4096]u8 = undefined;
    _ = try client.start(&out);
    client.completeWrite();

    // The client state machine rejects end_of_early_data in the server flight
    // because, after EE, the wait_cert_or_cr state does not accept it.
    try testing.expectError(
        error.UnexpectedMessage,
        client.processFlight(flight, client.policy),
    );
}

// RFC 8446 §4.5 — if the server accepted 0-RTT, the public processClientFinished
// entry point MUST reject a Finished that arrives before EndOfEarlyData, the
// same gate handleWaitClientFinished enforces. A caller using the direct API
// must not be able to accept a non-compliant 0-RTT client flight.
test "0-RTT: processClientFinished rejects Finished before EndOfEarlyData" {
    const resumption_master: hkdf.HkdfSha256.Prk = .init(.{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    });
    const psk = hkdf.HkdfSha256.resumptionPsk(resumption_master, &.{ 0x00, 0x00 });
    const identity = [_]u8{ 0x2c, 0x03, 0x5d, 0x82, 0x93, 0x59 };

    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;
    var ticket: ClientHandshake.SessionTicket = .init(0x262a6494, 0, .aes_128_gcm_sha256, 16384);
    ticket.identity.appendSliceAssumeCapacity(&identity);
    ticket.psk.appendSliceAssumeCapacity(&psk.data);

    var client_out: [4096]u8 = undefined;
    const ch_record = try client.startWithPsk(&ticket, &client_out, true);
    client.completeWrite();

    const Lookup = struct {
        const Self = @This();
        psk: []const u8,
        identity: []const u8,
        fn l(ctx: *anyopaque, id: []const u8) ?PskEntry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (mem.eql(u8, id, self.identity))
                return .{
                    .psk = self.psk,
                    .cipher_suite = .aes_128_gcm_sha256,
                    .max_early_data_size = 16384,
                    .alpn = null,
                };
            return null;
        }
    };
    var lookup_ctx: Lookup = .{ .psk = &psk.data, .identity = &identity };

    var server: ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &lookup_ctx, .lookup = Lookup.l },
        },
        .{
            .keypairs = try .init(.generate()),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(ch_record, &server_out);
    try testing.expect(server.early_rx != null);
    try testing.expect(!server.end_of_early_data_received);

    // Send the server flight to reach wait_client_finished with early_rx still
    // installed (EndOfEarlyData not yet received).
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    _ = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    try testing.expect(server.early_rx != null);
    try testing.expect(!server.end_of_early_data_received);

    // A direct Finished via the public API is rejected before decryption:
    // EndOfEarlyData was not received. The record bytes are irrelevant
    // because the guard fires before decryptProtected.
    var dummy: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.processClientFinished(&dummy),
    );
    try testing.expect(!server.isConnected());
}

// RFC 8446 §4.2.8 / RFC 10024 §4.1 — when a client sends multiple hybrid
// shares, the server chooses in its configured preference order.
test "preferredHybridShare follows server preference" {
    if (!capabilities.supportsHybridGroup(.server, .x25519_mlkem768) or
        !capabilities.supportsHybridGroup(.server, .secp256r1_mlkem768))
    {
        return error.SkipZigTest;
    }

    const preference = [_]NamedGroup{
        .secp256r1_mlkem768,
        .x25519_mlkem768,
    };
    var server: ServerHandshake = .init(
        .{ .hybrid_groups = &preference },
        try testConfig(.generate()),
    );
    defer server.deinit();

    var x25519_share: [1216]u8 = undefined;
    var p256_share: [1249]u8 = undefined;
    const offered = [_]client_hello.ParsedKemKeyShare{
        .{ .group = .x25519_mlkem768, .data = &x25519_share },
        .{ .group = .secp256r1_mlkem768, .data = &p256_share },
    };
    const selected = server.preferredHybridShare(&offered);
    try testing.expect(selected != null);
    try testing.expectEqual(NamedGroup.secp256r1_mlkem768, selected.?.group);
}

/// Deferred server keypairs with fixed scalars (RFC 7748 §6.1 Alice for
/// X25519) so a derived ServerHello share is checkable.
fn deferredTestKeyPairs() KeyPairs {
    return .initDeferred(.init(test_x25519_seed), .init(test_p256_seed_b));
}

/// Each standardized hybrid group with the deferred public key its
/// classical component needs (RFC 10024 §4).
const HybridDerivation = struct { group: NamedGroup, derived: std.EnumSet(KeyPairs.Public) };
const hybrid_derivations = [_]HybridDerivation{
    .{ .group = .x25519_mlkem768, .derived = .init(.{ .x25519 = true }) },
    .{ .group = .secp256r1_mlkem768, .derived = .init(.{ .p256 = true }) },
    .{ .group = .secp384r1_mlkem1024, .derived = .empty },
};

/// RFC 8446 §2 — drive a handshake from the ServerHello the server just
/// wrote to connected on both sides, then round-trip application data.
fn finishInMemoryHandshake(
    client: *ClientHandshake,
    server: *ServerHandshake,
    sh_record: []u8,
) !void {
    var client_out: [4096]u8 = undefined;
    var server_out: [4096]u8 = undefined;
    _ = try client.handleRecord(sh_record, &client_out);

    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const flight_ev = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished = switch (flight_ev) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    try server.processClientFinished(client_out[0..client_finished.len]);
    try testing.expect(server.isConnected());

    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );
    const server_app = try server.sendApplicationData("pong", &server_out);
    var server_app_mut: [128]u8 = undefined;
    @memcpy(server_app_mut[0..server_app.len], server_app);
    const app_ev = try client.handleRecord(server_app_mut[0..server_app.len], &client_out);
    try testing.expectEqualStrings("pong", app_ev.application_data);
}

// RFC 8446 §4.2.8, §7.4.2 — the server derives only the classical group the
// client selected, and the handshake reaches application data on it.
test "in-memory classical handshake on deferred keypairs reaches app data" {
    var client: ClientHandshake = .init(.{
        .keypairs = try .init(.generate()),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    client.policy.insecure_no_chain_anchor = true;
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch_record = try client.start(&client_out);
    client.completeWrite();

    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = deferredTestKeyPairs(),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const sh_record = try server.acceptClientHello(ch_record, &server_out);
    const first_group = firstFlightGroupForTest();
    try testing.expectEqual(first_group, server.negotiated_group);
    const expected_derived: std.EnumSet(KeyPairs.Public) = if (first_group == .x25519)
        .init(.{ .x25519 = true })
    else
        .init(.{ .p256 = true });
    try testing.expect(server.keypairs.derived.eql(expected_derived));

    try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    // Derivation happened once, and the selected public key survives the
    // handshake.
    if (first_group == .x25519) {
        try testing.expectEqualSlices(
            u8,
            &test_x25519_public,
            &server.keypairs.x25519.public_key.data,
        );
    } else {
        const expected = try p256.KeyPair.generateDeterministic(.init(test_p256_seed_b));
        try testing.expectEqualSlices(
            u8,
            &expected.public_key.data,
            &server.keypairs.p256.public_key.data,
        );
    }
}

// RFC 10024 §4 — every standardized hybrid group completes an in-memory
// authenticated handshake and protects application data with the composed
// ECDHE + ML-KEM shared secret. The server's classical keys start deferred:
// encapsulation derives exactly the one the group uses.
test "in-memory RFC 10024 hybrid group matrix reaches app data" {
    var tested = false;

    for (hybrid_derivations) |case| {
        const group = case.group;
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;

        const enabled_groups = [_]NamedGroup{group};
        var client_keys: KeyPairs = try .init(.generate());
        if (group == .secp384r1_mlkem1024) client_keys.p384 = try .generate();
        var client: ClientHandshake = .init(.{
            .keypairs = client_keys,
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .hybrid = .{
                .supported_groups = &enabled_groups,
                .initial_key_share = group,
            },
        });
        client.policy.insecure_no_chain_anchor = true;
        defer client.deinit();

        var client_out: [4096]u8 = undefined;
        const ch_record = try client.start(&client_out);
        client.completeWrite();

        var config: Config = .{
            .keypairs = deferredTestKeyPairs(),
            .random = .zero,
        };
        if (group == .secp384r1_mlkem1024)
            config.keypairs.p384 = try .generate();
        var server: ServerHandshake = .init(.{ .hybrid_groups = &enabled_groups }, config);
        defer server.deinit();

        var server_out: [4096]u8 = undefined;
        const sh_record = try server.acceptClientHello(ch_record, &server_out);
        try testing.expectEqual(group, server.negotiated_group);
        try testing.expect(server.keypairs.derived.eql(case.derived));

        try finishInMemoryHandshake(&client, &server, server_out[0..sh_record.len]);
    }

    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.1.4, RFC 10024 §4.1 — advertising a hybrid group without an
// initial share lets the server select it through HRR; ClientHello2 then
// carries exactly that group's full hybrid share. ClientHello1 carries real
// X25519 and P-256 shares the server passes over, so HRR derives nothing and
// ClientHello2 derives only the hybrid's classical key.
test "RFC 10024 hybrid group matrix negotiates through HRR" {
    var tested = false;

    for (hybrid_derivations) |case| {
        const group = case.group;
        if (!capabilities.supportsHybridGroup(.server, group)) continue;
        tested = true;

        const enabled_groups = [_]NamedGroup{group};
        var client_keys: KeyPairs = try .init(.generate());
        if (group == .secp384r1_mlkem1024) client_keys.p384 = try .generate();
        var client: ClientHandshake = .init(.{
            .keypairs = client_keys,
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .hybrid = .{
                .supported_groups = &enabled_groups,
                .initial_key_share = null,
            },
        });
        defer client.deinit();

        var client_out: [4096]u8 = undefined;
        const ch1_record = try client.start(&client_out);
        client.completeWrite();
        const ch1_header = try frame.parseHeader(ch1_record);
        const ch1_body = ch1_record[frame.header_len..][0..ch1_header.length()];
        const ch1 = try client_hello.parse(ch1_body, .{});
        try testing.expect(ch1.public_key != null and ch1.public_key_p256 != null);

        var config: Config = .{
            .keypairs = deferredTestKeyPairs(),
            .random = .zero,
        };
        if (group == .secp384r1_mlkem1024)
            config.keypairs.p384 = try .generate();
        var server: ServerHandshake = .init(.{ .hybrid_groups = &enabled_groups }, config);
        defer server.deinit();

        var server_out: [4096]u8 = undefined;
        const hrr_record = try server.acceptClientHello(ch1_record, &server_out);
        const hrr_header = try frame.parseHeader(hrr_record);
        const hrr = try server_hello.parseHelloRetryRequest(
            hrr_record[frame.header_len..][0..hrr_header.length()],
        );
        try testing.expectEqual(group, hrr.selected_group.?);
        try testing.expect(server.keypairs.derived.eql(.empty));

        var hrr_rx: [4096]u8 = undefined;
        @memcpy(hrr_rx[0..hrr_record.len], hrr_record);
        const ch2_event = try client.handleRecord(hrr_rx[0..hrr_record.len], &client_out);
        const ch2_record = switch (ch2_event) {
            .write => |record| record,
            else => return error.UnexpectedEvent,
        };
        client.completeWrite();

        const ch2_header = try frame.parseHeader(ch2_record);
        const ch2 = try client_hello.parse(
            ch2_record[frame.header_len..][0..ch2_header.length()],
            .{},
        );
        try testing.expectEqual(group, ch2.hybrid_key_shares.get(0).group);
        try testing.expect(ch2.public_key == null);
        try testing.expect(ch2.public_key_p256 == null);
        try testing.expect(ch2.public_key_p384 == null);

        const sh_record = try server.acceptClientHello(ch2_record, &server_out);
        try testing.expectEqual(group, server.negotiated_group);
        try testing.expect(server.keypairs.derived.eql(case.derived));
        _ = try client.handleRecord(server_out[0..sh_record.len], &client_out);
        try testing.expectEqual(group, client.retry_selected_group.?);
    }

    if (!tested) return error.SkipZigTest;
}

// RFC 8446 §4.2.7, RFC 10024 §4 — a server that has not enabled hybrid
// groups may ignore a valid hybrid share and select an offered classical share.
test "hybrid share requires explicit server policy" {
    if (!capabilities.supportsHybridGroup(.client, .secp256r1_mlkem768))
        return error.SkipZigTest;

    var client_keys: KeyPairs = .initWithP256(
        .generate(),
        try .generateDeterministic(.init(test_p256_seed_a)),
    );
    defer client_keys.secureZero();
    var hybrid_key = try hybrid_kex.ClientKeyPair.generate(.secp256r1_mlkem768);
    defer hybrid_key.deinit();
    var hybrid_public: [hybrid_kex.max_client_share_len]u8 = undefined;
    const public_key = try hybrid_key.publicKey(&client_keys, &hybrid_public);
    const share: client_hello.KemShare = .{
        .group = .secp256r1_mlkem768,
        .data = public_key,
    };
    var ch_buf: [4096]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = client_keys.x25519.public_key,
        .public_key_p256 = client_keys.p256.public_key,
        .public_key_p384 = null,
        .server_name = null,
        .alpn_protocols = &.{},
        .hybrid_groups = &.{share.group},
        .hybrid_share = share,
    });
    var ch_record: [4096]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    _ = try server.acceptClientHello(
        ch_record[0 .. frame.header_len + ch.len],
        &server_out,
    );
    try testing.expectEqual(NamedGroup.x25519, server.negotiated_group);
}

// RFC 8446 §4.1.4 — full HelloRetryRequest round trip in memory: the client
// advertises secp256r1 in supported_groups but sends only an X25519 key_share,
// the server emits an HRR selecting secp256r1, the client sends ClientHello2
// with a secp256r1 key_share, and the handshake completes to connected with a
// working application-data round trip. Exercises both state machines and the
// §4.4.1 transcript collapse end-to-end.
test "in-memory HRR round trip reaches app data" {
    const client_keypair: x25519.KeyPair = .generate();

    var client_keypairs: KeyPairs = try .init(client_keypair);
    client_keypairs.p256 = try .generateDeterministic(.init(@splat(0x53)));
    var client: ClientHandshake = .init(.{
        .keypairs = client_keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;

    // ClientHello1: advertise x25519 + secp256r1 in supported_groups but send
    // a GREASE key_share (patch the X25519 key_share group to 0x6a6a) so the
    // server has no matching key_share and must HRR. The client still has its
    // real x25519/p256 keypairs for ClientHello2.
    var ch1_buf: [512]u8 = undefined;
    const first_group = firstFlightGroupForTest();
    const ch1 = (try client_hello.encodeRetry(&ch1_buf, .{
        .random = .zero,
        .x25519_public_key = client.keypairs.x25519.public_key,
        .p256_public_key = client.keypairs.p256.public_key,
        .p384_public_key = null,
        .selected_group = first_group,
        .cookie = null,
        .server_name = null,
        .alpn_protocols = &.{},
    })).msg;
    patchClientHelloKeyShareGroup(@constCast(ch1), 0x6a6a);
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..ch1.len], ch1);
    client.injectClientHello(ch1);
    client.pending_write.mark();
    client.completeWrite();

    // Deferred keys: HRR names a group without deriving anything, and
    // ClientHello2 derives the X25519 key alone (#136).
    var server: ServerHandshake = .init(
        .{},
        .{
            .keypairs = deferredTestKeyPairs(),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const hrr_record = try server.acceptClientHello(
        ch1_record[0 .. frame.header_len + ch1.len],
        &server_out,
    );
    // The server must have emitted an HRR selecting a supported group (x25519,
    // the first in the client's supported_groups that the server supports).
    const hrr_hdr = try frame.parseHeader(hrr_record);
    const hrr = try server_hello.parseHelloRetryRequest(
        hrr_record[frame.header_len..][0..hrr_hdr.length()],
    );
    try testing.expectEqual(first_group, hrr.selected_group.?);
    try testing.expectEqual(.wait_ch, server.state);
    try testing.expect(server.keypairs.derived.eql(.empty));

    // Client consumes the HRR and emits ClientHello2 as a framed .write event.
    var client_out: [1024]u8 = undefined;
    var hrr_rx: [128]u8 = undefined;
    @memcpy(hrr_rx[0..hrr_record.len], hrr_record);
    const ch2_event = try client.handleRecord(hrr_rx[0..hrr_record.len], &client_out);
    const ch2_msg = switch (ch2_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.retry_selected_group != null);
    try testing.expectEqual(hrr.selected_group.?, client.retry_selected_group.?);

    var ch2_record: [1024]u8 = undefined;
    @memcpy(ch2_record[0..ch2_msg.len], ch2_msg);
    const ch2_header = try frame.parseHeader(ch2_record[0..ch2_msg.len]);
    try testing.expectEqual(frame.ContentType.handshake, ch2_header.content_type);
    try testing.expectEqual(ch2_msg.len - frame.header_len, ch2_header.length());

    // Server accepts ClientHello2 and emits ServerHello.
    const sh_record = try server.acceptClientHello(ch2_record[0..ch2_msg.len], &server_out);
    try testing.expectEqual(.wait_client_finished, server.state);
    const expected_derived: std.EnumSet(KeyPairs.Public) = if (first_group == .x25519)
        .init(.{ .x25519 = true })
    else
        .init(.{ .p256 = true });
    try testing.expect(server.keypairs.derived.eql(expected_derived));
    // Client processes the real ServerHello (post-HRR).
    try client.processServerHello(sh_record[frame.header_len..]);

    // Server sends the authenticated flight.
    var signer = try signature.PrivateKey.fromP256Scalar(serverEcdsaScalar()[0..32]);
    defer signer.deinit();
    var plaintext: [4096]u8 = undefined;
    const flight_record = try server.sendAuthenticatedFlight(
        &.{serverEcdsaCertDer()},
        signer.signer(),
        &plaintext,
        &server_out,
    );
    const flight_event = try client.handleRecord(server_out[0..flight_record.len], &client_out);
    const client_finished_record = switch (flight_event) {
        .write => |w| w,
        else => return error.UnexpectedEvent,
    };
    client.completeWrite();
    try testing.expect(client.isConnected());

    try server.processClientFinished(client_out[0..client_finished_record.len]);
    try testing.expect(server.isConnected());

    // Application-data round trip under the post-HRR keys.
    const client_app = try client.sendApplicationData("ping", &client_out);
    client.completeWrite();
    try testing.expectEqualStrings(
        "ping",
        try server.receiveApplicationData(client_out[0..client_app.len]),
    );

    const server_app = try server.sendApplicationData("pong", &server_out);
    var server_app_mut: [128]u8 = undefined;
    @memcpy(server_app_mut[0..server_app.len], server_app);
    const ev = try client.handleRecord(server_app_mut[0..server_app.len], &client_out);
    try testing.expectEqualStrings("pong", ev.application_data);
}

test "acceptClientHello: server suite preference" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    const suites = [_]CipherSuite{.aes_256_gcm_sha384};
    hs.supportSuites(&suites);
    var out: [256]u8 = undefined;
    const sh_record = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    const hdr = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..hdr.length()]);
    try testing.expectEqual(.aes_256_gcm_sha384, sh.cipher_suite);
}

// RFC 6066 §3 — server_name extension: server must be able to read the
// requested hostname to select the appropriate certificate.
test "acceptClientHello: exposes SNI via clientServerName" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{},
    );
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    _ = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    try testing.expectEqualStrings("example.com", hs.clientServerName().?);
}

// RFC 6066 §3 — SNI is optional; no server_name extension means null.
test "acceptClientHello: clientServerName is null when SNI absent" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    _ = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    try testing.expectEqual(null, hs.clientServerName());
}

test "acceptClientHello: rejects unsupported suite" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    patchClientHelloCipherSuites(ch, null);
    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    try testing.expectError(
        error.UnsupportedCipherSuite,
        hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out),
    );
}

// RFC 8446 §4.1.2, §9.3 — servers ignore unknown cipher-suite code points and
// negotiate a recognized alternative from the same ClientHello vector.
test "acceptClientHello: ignores unknown cipher suites in mixed list" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    // Unknown code points surround one recognized alternative.
    patchClientHelloCipherSuites(ch, .aes_256_gcm_sha384);

    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    const sh_record = try hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out);
    const sh_hdr = try frame.parseHeader(sh_record);
    const sh = try server_hello.parse(sh_record[frame.header_len..][0..sh_hdr.length()]);
    try testing.expectEqual(.aes_256_gcm_sha384, sh.cipher_suite);
}

// RFC 8446 §2 — the server must not emit an ephemeral share for a group not
// offered by the client.
test "acceptClientHello: rejects ClientHello with no shared group" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const first_group = @backingInt(firstFlightGroupForTest());
    var i: usize = 0;
    while (i + 1 < ch.len) : (i += 1) {
        if (memx.readInt(u16, ch_buf[i..][0..2]) == first_group) {
            ch_buf[i..][0..2].* = .{ 0x6a, 0x6a };
        }
    }

    var record: [1024]u8 = undefined;
    const header: frame.Header = .init(.handshake, @intCast(ch.len));
    header.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch.len], ch);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    try testing.expectError(
        error.UnsupportedKeyShare,
        hs.acceptClientHello(record[0 .. frame.header_len + ch.len], &out),
    );
}

// RFC 8446 §5.1 — server reassembles a ClientHello whose handshake body is
// split across two TLS records and responds with a ServerHello.
test "handleRecord: reassembles ClientHello split across records" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});

    // Split the handshake message body after the 4-byte header.
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);
    try testing.expectEqual(.wait_ch, hs.state);

    const remaining = ch_msg.len - split_at;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch_msg[split_at..]);

    const ev2 = try hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out);
    try testing.expectEqual(.wait_client_finished, hs.state);
    const sh_hdr = try frame.parseHeader(ev2.write);
    try testing.expectEqual(frame.ContentType.handshake, sh_hdr.content_type);
}

// RFC 8446 §5.1 — server reassembles a ClientHello whose 4-byte handshake
// header is in one record and the entire body is in a second record.
test "handleRecord: reassembles ClientHello with header and body in separate records" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});

    // Split immediately after the 4-byte handshake header.
    const split_at: usize = handshake_header_len;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);

    const remaining = ch_msg.len - split_at;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch_msg[split_at..]);

    const ev2 = try hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out);
    try testing.expectEqual(.wait_client_finished, hs.state);
    _ = ev2.write;
}

// RFC 8446 §5.1 — a ChangeCipherSpec record arriving while a ClientHello
// fragment is pending is illegal (short of any valid CCS compatibility window).
test "handleRecord: rejects CCS while ClientHello fragment pending" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);

    // CCS is illegal mid-fragment regardless of HRR state.
    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectError(error.UnexpectedRecord, hs.handleRecord(&ccs, &out));
}

// RFC 8446 §5.1 — an alert record while a ClientHello fragment is pending
// terminates the connection; the partial ClientHello is discarded.
test "handleRecord: processes alert while ClientHello fragment pending" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);

    // A fatal alert terminates the connection mid-fragment.
    var alert_rec = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28 };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&alert_rec, &out));
    // RFC 8446 §6.2 — the peer's exact level/description is retained (#85).
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §6 — a plaintext fatal alert before the ClientHello aborts and
// records the peer's exact level/description; reinitialization starts null (#85).
test "handleRecord: plaintext fatal alert in wait_ch records detail" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [64]u8 = undefined;
    try testing.expect(hs.lastPeerAlert() == null);

    var alert_rec = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x0a };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&alert_rec, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        hs.lastPeerAlert(),
    );

    // Deinit + reinitialization of the same engine starts null (#85).
    hs.deinit();
    hs = .init(.{}, try testConfig(.generate()));
    try testing.expect(hs.lastPeerAlert() == null);
}

// RFC 8446 §6 — AlertLevel and AlertDescription are non-exhaustive; unknown
// codes are legal on the wire and must be preserved verbatim for diagnostics.
test "handleRecord: unknown alert codes are preserved" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [64]u8 = undefined;

    var unknown = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x05, 0xee };
    try testing.expectError(error.PeerAlert, hs.handleRecord(&unknown, &out));
    try testing.expect(hs.lastPeerAlert() != null);
    const got = hs.lastPeerAlert().?;
    try testing.expectEqual(@as(u8, 5), @backingInt(got.level));
    try testing.expectEqual(@as(u8, 0xee), @backingInt(got.description));
}

// RFC 8446 §6 — a later non-close_notify alert replaces an earlier one;
// close_notify (§6.1) and malformed records leave the stored detail unchanged.
test "handleRecord: lastPeerAlert replaced by later alert, preserved by close/malformed" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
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
    try testing.expectEqual(Event.closed, try hs.handleRecord(&close, &out));
    var bad = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x03, 0x02, 0x28, 0x00 };
    try testing.expectError(error.InvalidAlertLength, hs.handleRecord(&bad, &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .warning, .description = .user_canceled }),
        hs.lastPeerAlert(),
    );
}

// RFC 8446 §5.1 — a fragmented ClientHello without a caller-provided
// reassembly buffer is rejected with IncompleteRecord (maps to decode_error).
test "handleRecord: rejects fragmented ClientHello without reassembly buffer" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});

    // Split after the 4-byte handshake header so the record is shorter
    // than the handshake message.
    const split_at: usize = handshake_header_len;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [256]u8 = undefined;
    // No useHandshakeBuffer call — fragmentation must be rejected.
    try testing.expectError(
        error.IncompleteRecord,
        hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out),
    );
}

// RFC 8446 §5.1 — a reassembled ClientHello whose content fails parsing resets
// reassembly state so the caller can retry with a fresh ClientHello.
test "handleRecord: state reset after invalid fragmented ClientHello" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});

    // Split halfway through the body.
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;
    _ = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);

    // Fill the rest with garbage — assembles into an invalid CH.
    const remaining = ch_msg.len - split_at;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memset(rec2[frame.header_len..][0..remaining], 0x00);

    // A parse error is expected; state must be reset regardless of which
    // malformed-extension check catches the all-zero tail first.
    if (hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out)) |_| {
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.DuplicateExtension, error.InvalidExtensionLength => {},
        else => return err,
    }

    // State reset verified: a fresh complete ClientHello should succeed.
    var record: [1024]u8 = undefined;
    const record_hdr: frame.Header = .init(.handshake, @intCast(ch_msg.len));
    record_hdr.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch_msg.len], ch_msg);
    _ = try hs.handleRecord(record[0 .. frame.header_len + ch_msg.len], &out);
}

// RFC 8446 §5.1 — extra handshake bytes after the completed fragmented
// ClientHello are not part of the ClientHello and must not be silently dropped.
test "handleRecord: rejects trailing bytes after fragmented ClientHello" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    const split_at = handshake_header_len + (ch_msg.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch_msg[0..split_at]);

    var hs: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;
    _ = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);

    const remaining = ch_msg.len - split_at;
    const trailing = [_]u8{ @backingInt(HandshakeType.finished), 0, 0, 0 };
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining + trailing.len));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch_msg[split_at..]);
    @memcpy(rec2[frame.header_len + remaining ..][0..trailing.len], &trailing);

    try testing.expectError(
        error.UnexpectedMessage,
        hs.handleRecord(rec2[0 .. frame.header_len + remaining + trailing.len], &out),
    );

    var record: [1024]u8 = undefined;
    const record_hdr: frame.Header = .init(.handshake, @intCast(ch_msg.len));
    record_hdr.write(record[0..frame.header_len]);
    @memcpy(record[frame.header_len..][0..ch_msg.len], ch_msg);
    _ = try hs.handleRecord(record[0 .. frame.header_len + ch_msg.len], &out);
}

// RFC 8446 §5.1 — after HelloRetryRequest, a ClientHello2 split across
// multiple records is reassembled and processed.
test "handleRecord: reassembles ClientHello2 split across records after HRR" {
    const client_keypair: x25519.KeyPair = .generate();
    const server_keypair: x25519.KeyPair = .generate();

    // CH1 with a non-X25519 key share triggers HRR.
    var ch1_buf: [512]u8 = undefined;
    const ch1 = try encodeClientHelloForTest(&ch1_buf, client_keypair.public_key, null, &.{});
    var hrr_ch1_buf: [512]u8 = undefined;
    const hrr_ch1 = clientHelloWithKeyShareGroup(
        &hrr_ch1_buf,
        ch1,
        0x6a6a,
    );
    var ch1_record: [1024]u8 = undefined;
    const ch1_header: frame.Header = .init(.handshake, @intCast(hrr_ch1.len));
    ch1_header.write(ch1_record[0..frame.header_len]);
    @memcpy(ch1_record[frame.header_len..][0..hrr_ch1.len], hrr_ch1);

    var hs: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;
    _ = try hs.acceptClientHello(
        ch1_record[0 .. frame.header_len + hrr_ch1.len],
        &out,
    );
    try testing.expectEqual(.wait_ch, hs.state);

    // Dummy CCS after HRR.
    var ccs = [_]u8{ 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };
    try testing.expectEqual(Event.none, try hs.handleRecord(&ccs, &out));

    // CH2 with X25519 key share, split across records.
    var ch2_buf: [512]u8 = undefined;
    const ch2 = try encodeClientHelloForTest(&ch2_buf, client_keypair.public_key, null, &.{});
    const split_at = handshake_header_len + (ch2.len - handshake_header_len) / 2;

    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, @intCast(split_at));
    hdr1.write(rec1[0..frame.header_len]);
    @memcpy(rec1[frame.header_len..][0..split_at], ch2[0..split_at]);

    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + split_at], &out);
    try testing.expectEqual(Event.none, ev1);

    const remaining = ch2.len - split_at;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch2[split_at..]);

    const ev2 = try hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out);
    try testing.expectEqual(.wait_client_finished, hs.state);
    _ = ev2.write;
}

// RFC 8446 §5.1 — a client Finished handshake message fragmented across two
// encrypted records is reassembled and verified.
test "handleRecord: reassembles fragmented client Finished across encrypted records" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    // Encode the client Finished handshake message.
    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &s.client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };

    // Split the Finished after the 4-byte handshake header.
    // Record 1: handshake header (type + 3-byte length).
    // Record 2: verify_data body.
    const split_at: usize = handshake_header_len;

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var wire1: [128]u8 = undefined;
    const rec1 = try client_tx.encrypt(.handshake, fin[0..split_at], &wire1);
    var wire2: [128]u8 = undefined;
    const rec2 = try client_tx.encrypt(.handshake, fin[split_at..], &wire2);

    var out: [64]u8 = undefined;
    const ev1 = try server.handleRecord(wire1[0..rec1.len], &out);
    try testing.expectEqual(Event.none, ev1);
    try testing.expectEqual(.wait_client_finished, server.state);

    const ev2 = try server.handleRecord(wire2[0..rec2.len], &out);
    try testing.expectEqual(Event.none, ev2);
    try testing.expectEqual(.connected, server.state);
}

// RFC 8446 §5.1 — an interleaved non-handshake encrypted record while a
// Finished fragment is pending is rejected with UnexpectedMessage, which
// maps to a fatal unexpected_message alert.
test "handleRecord: rejects interleaved alert during Finished fragment reassembly" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    // Encode the client Finished and take the first 4 bytes (header only).
    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &s.client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };

    // First fragment: 4-byte handshake header only.
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var wire1: [128]u8 = undefined;
    const rec1 = try client_tx.encrypt(.handshake, fin[0..handshake_header_len], &wire1);

    // Encrypt a fatal interleaved alert with seq=1.
    var alert_msg: [2]u8 = undefined;
    _ = alert.encode(&alert_msg, .fatal, .unexpected_message) catch unreachable;
    var alert_wire: [64]u8 = undefined;
    const alert_rec = try client_tx.encrypt(.alert, &alert_msg, &alert_wire);

    var out: [64]u8 = undefined;
    const ev1 = try server.handleRecord(wire1[0..rec1.len], &out);
    try testing.expectEqual(Event.none, ev1);

    // The interleaved alert must be rejected with UnexpectedMessage.
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(alert_wire[0..alert_rec.len], &out),
    );
    try testing.expectEqual(.wait_client_finished, server.state);
}

// RFC 8446 §5.1 — a plaintext outer record interleaved while a Finished
// fragment is pending is also rejected before normal CCS/alert handling.
test "handleRecord: rejects plaintext alert during Finished fragment reassembly" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    var fin_plain: [64]u8 = undefined;
    const fin = switch (server.suite_state) {
        inline .sha256, .sha384 => |*s| blk: {
            const th = s.transcript.peek();
            break :blk try finished.encode(
                @TypeOf(s.transcript),
                &fin_plain,
                &s.client_finished_key.data,
                &th,
            );
        },
        else => unreachable,
    };

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var wire1: [128]u8 = undefined;
    const rec1 = try client_tx.encrypt(.handshake, fin[0..handshake_header_len], &wire1);
    var out: [64]u8 = undefined;
    try testing.expectEqual(Event.none, try server.handleRecord(wire1[0..rec1.len], &out));

    var alert_rec = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x00 };
    try testing.expectError(error.UnexpectedMessage, server.handleRecord(&alert_rec, &out));
}

// RFC 8446 §6.2 — an encrypted fatal alert while waiting for the client
// Finished aborts and records the peer's exact level/description (#85).
test "handleRecord: encrypted fatal alert while waiting for Finished records detail" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var wire: [64]u8 = undefined;
    const fatal = [_]u8{ 0x02, 0x28 }; // fatal, handshake_failure
    const rec = try client_tx.encrypt(.alert, &fatal, &wire);

    var out: [64]u8 = undefined;
    try testing.expect(server.lastPeerAlert() == null);
    try testing.expectError(error.PeerAlert, server.handleRecord(wire[0..rec.len], &out));
    try testing.expectEqual(.wait_client_finished, server.state);
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .handshake_failure }),
        server.lastPeerAlert(),
    );
}

// RFC 8446 §6 — once handshake traffic keys are installed, alerts are protected;
// a plaintext outer alert while waiting for client Finished is unexpected.
test "handleRecord: rejects plaintext alert while waiting for Finished" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    var alert_rec = [_]u8{ 0x15, 0x03, 0x03, 0x00, 0x02, 0x01, 0x00 };
    var out: [64]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, server.handleRecord(&alert_rec, &out));
}

// RFC 8446 §5.1 — encrypted handshake records must carry a non-empty
// handshake fragment while waiting for client Finished.
test "handleRecord: rejects zero-length encrypted handshake while waiting for Finished" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x11)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x22)));
    var ch_buf: [512]u8 = undefined;
    const ch = try encodeClientHelloForTest(&ch_buf, client_keypair.public_key, null, &.{});
    var ch_record: [1024]u8 = undefined;
    const ch_header: frame.Header = .init(.handshake, @intCast(ch.len));
    ch_header.write(ch_record[0..frame.header_len]);
    @memcpy(ch_record[frame.header_len..][0..ch.len], ch);

    var server: ServerHandshake = .init(.{}, try testConfig(server_keypair));
    defer server.deinit();
    var sh_out: [256]u8 = undefined;
    _ = try server.acceptClientHello(ch_record[0 .. frame.header_len + ch.len], &sh_out);
    var flight_out: [512]u8 = undefined;
    _ = try server.sendAnonymousFlightForTest(&flight_out);

    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var wire: [64]u8 = undefined;
    const rec = try client_tx.encrypt(.handshake, "", &wire);

    var out: [64]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(wire[0..rec.len], &out),
    );
}

// RFC 8446 §5.1 — handshake header (first 4 bytes of the handshake message)
// may itself be split across TLS records. The server buffers partial header
// bytes until enough have arrived to validate the handshake type and compute
// the expected total message length.
test "handleRecord: reassembles ClientHello when handshake header is split after 1 byte" {
    const client_keypair: x25519.KeyPair = .generate();
    var ch_buf: [512]u8 = undefined;
    const ch_msg = try encodeClientHelloForTest(
        &ch_buf,
        client_keypair.public_key,
        "example.com",
        &.{"h2"},
    );

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;

    // Record 1: just the first byte of the handshake header (handshake type = 0x01).
    var rec1: [1024]u8 = undefined;
    const hdr1: frame.Header = .init(.handshake, 1);
    hdr1.write(rec1[0..frame.header_len]);
    rec1[frame.header_len] = ch_msg[0]; // handshake type byte
    const ev1 = try hs.handleRecord(rec1[0 .. frame.header_len + 1], &out);
    try testing.expectEqual(Event.none, ev1);

    // Record 2: remaining 3 bytes of handshake header plus the full body.
    const remaining = ch_msg.len - 1;
    var rec2: [1024]u8 = undefined;
    const hdr2: frame.Header = .init(.handshake, @intCast(remaining));
    hdr2.write(rec2[0..frame.header_len]);
    @memcpy(rec2[frame.header_len..][0..remaining], ch_msg[1..]);
    const ev2 = try hs.handleRecord(rec2[0 .. frame.header_len + remaining], &out);
    try testing.expectEqual(.wait_client_finished, hs.state);
    _ = ev2.write;
}

// RFC 8446 §5.1 — a fragmented KeyUpdate (RECORD_LENGTH=1 style) is
// reassembled across handshake records and processed correctly.
test "handleRecord: server reassembles 1-byte fragmented KeyUpdate(update_requested)" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var server_tx_old = try server.tx.clone();
    defer server_tx_old.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    const ku_req = @backingInt(KeyUpdateRequest.update_requested);
    const ku_parts = [_][]const u8{
        &[_]u8{ku_type},
        &[_]u8{0x00},
        &[_]u8{0x00},
        &[_]u8{0x01},
        &[_]u8{ku_req},
    };

    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;

    // Feed first 4 bytes — server accumulates in ku_frag, returns .none.
    for (ku_parts[0..4]) |part| {
        var wire_buf: [64]u8 = undefined;
        const wire = try client_tx.encrypt(.handshake, part, &wire_buf);
        @memcpy(rx_buf[0..wire.len], wire);
        const ev = try server.handleRecord(rx_buf[0..wire.len], &out);
        try testing.expectEqual(Event.none, ev);
    }

    // Feed final byte — server completes reassembly and responds.
    {
        var wire_buf: [64]u8 = undefined;
        const wire = try client_tx.encrypt(.handshake, ku_parts[4], &wire_buf);
        @memcpy(rx_buf[0..wire.len], wire);
        const ev = try server.handleRecord(rx_buf[0..wire.len], &out);
        try testing.expect(ev == .key_update);
        try testing.expectEqual(true, ev.key_update.rx);
        try testing.expectEqual(true, ev.key_update.tx);
        const resp = ev.key_update.response.?;
        var resp_buf: [64]u8 = undefined;
        @memcpy(resp_buf[0..resp.len], resp);

        // Response: KeyUpdate(update_not_requested), encrypted under OLD tx key.
        const dec = try server_tx_old.decrypt(resp_buf[0..resp.len]);
        try testing.expectEqual(.handshake, dec.content_type);
        try testing.expectEqualSlices(u8, &.{
            @backingInt(HandshakeType.key_update),              0x00, 0x00, 0x01,
            @backingInt(KeyUpdateRequest.update_not_requested),
        }, dec.content);
        server.completeWrite();
    }

    // Server rx keys ratcheted; app data under new client key must decrypt.
    var client_tx_1 = try server.rx.clone();
    defer client_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try client_tx_1.encrypt(.application_data, "after", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev_after = try server.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "after", ev_after.application_data);
}

// RFC 8446 §4.6.3 — fragmented KeyUpdate(update_not_requested) ratchets only
// the receive key with no response.
test "handleRecord: fragmented KeyUpdate(update_not_requested) works" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    const ku_nr = @backingInt(KeyUpdateRequest.update_not_requested);
    const ku_parts = [_][]const u8{
        &[_]u8{ku_type},
        &[_]u8{0x00},
        &[_]u8{0x00},
        &[_]u8{0x01},
        &[_]u8{ku_nr},
    };

    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;

    for (ku_parts[0..]) |part| {
        var wire_buf: [64]u8 = undefined;
        const wire = try client_tx.encrypt(.handshake, part, &wire_buf);
        @memcpy(rx_buf[0..wire.len], wire);
        const ev = try server.handleRecord(rx_buf[0..wire.len], &out);
        // The final fragment completes the KeyUpdate and surfaces as
        // key_update with rx=true, tx=false, response=null. Earlier
        // fragments return .none while reassembly is in progress.
        if (ev == .key_update) {
            try testing.expectEqual(true, ev.key_update.rx);
            try testing.expectEqual(false, ev.key_update.tx);
            try testing.expectEqual(@as(?[]const u8, null), ev.key_update.response);
        } else {
            try testing.expectEqual(Event.none, ev);
        }
    }

    // Server rx ratcheted; app data under new key works.
    var client_tx_1 = try server.rx.clone();
    defer client_tx_1.deinit();
    var app_buf: [64]u8 = undefined;
    const app_wire = try client_tx_1.encrypt(.application_data, "data", &app_buf);
    var app_rx: [64]u8 = undefined;
    @memcpy(app_rx[0..app_wire.len], app_wire);
    const ev_after = try server.handleRecord(app_rx[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "data", ev_after.application_data);
}

// RFC 8446 §5.1 — a non-KeyUpdate handshake fragment must be rejected.
test "handleRecord: non-KeyUpdate fragment starts are rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const bad_type: u8 = @backingInt(HandshakeType.finished);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{bad_type}, &wire_buf);

    var out: [256]u8 = undefined;
    const result = server.handleRecord(wire, &out);
    try testing.expectError(error.UnexpectedMessage, result);
}

// RFC 8446 §5.1 — a KeyUpdate immediately preceding a key change must align
// with a record boundary and is rejected before ratcheting if trailing bytes
// share its record.
test "handleRecord: KeyUpdate with trailing record bytes is rejected before ratchet" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    const ku_nr = @backingInt(KeyUpdateRequest.update_not_requested);
    const bad = [_]u8{ ku_type, 0x00, 0x00, 0x01, ku_nr, 0xff };

    var wire_buf: [128]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &bad, &wire_buf);
    var rx_buf: [128]u8 = undefined;
    @memcpy(rx_buf[0..wire.len], wire);
    var out: [256]u8 = undefined;
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..wire.len], &out),
    );
    try testing.expectEqual(@as(usize, 0), server.ku_frag.len);

    const app_wire = try client_tx.encrypt(.application_data, "old epoch", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    const ev = try server.handleRecord(rx_buf[0..app_wire.len], &out);
    try testing.expectEqualSlices(u8, "old epoch", ev.application_data);
}

// RFC 8446 §5.1 — interleaving application data during fragment reassembly
// is rejected and clears the fragment state.
test "handleRecord: app-data interleaving during KeyUpdate reassembly is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;
    @memcpy(rx_buf[0..wire.len], wire);
    _ = try server.handleRecord(rx_buf[0..wire.len], &out);
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);

    const app_wire = try client_tx.encrypt(.application_data, "nope", &wire_buf);
    @memcpy(rx_buf[0..app_wire.len], app_wire);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..app_wire.len], &out),
    );
    try testing.expectEqual(@as(usize, 0), server.ku_frag.len);
}

// RFC 8446 §5.1 — direct application-data receive must preserve the same
// fragmented-KeyUpdate record interlock as handleRecord.
test "receiveApplicationData: app-data interleaving during KeyUpdate reassembly is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    var out: [256]u8 = undefined;
    _ = try server.handleRecord(wire, &out);
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);

    const app_wire = try client_tx.encrypt(.application_data, "nope", &wire_buf);
    try testing.expectError(error.UnexpectedRecord, server.receiveApplicationData(app_wire));
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);
}

// RFC 8446 §5.1 — interleaving an alert during fragment reassembly is rejected
// before alert handling and clears the fragment state.
test "handleRecord: alert interleaving during KeyUpdate reassembly is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;
    @memcpy(rx_buf[0..wire.len], wire);
    _ = try server.handleRecord(rx_buf[0..wire.len], &out);
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);

    var alert_msg: [2]u8 = undefined;
    _ = alert.encode(&alert_msg, .fatal, .unexpected_message) catch unreachable;
    const alert_wire = try client_tx.encrypt(.alert, &alert_msg, &wire_buf);
    @memcpy(rx_buf[0..alert_wire.len], alert_wire);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..alert_wire.len], &out),
    );
    try testing.expectEqual(@as(usize, 0), server.ku_frag.len);
}

// RFC 8446 §6.1/§6.2 — connected close_notify is a clean close and never sets
// lastPeerAlert; a connected fatal alert records its exact level/description
// for the caller to log after error.PeerAlert (#85).
test "handleRecord: connected close_notify is clean, fatal alert records detail" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();
    var out: [64]u8 = undefined;
    var rx_buf: [64]u8 = undefined;
    var wire_buf: [64]u8 = undefined;

    try testing.expect(server.lastPeerAlert() == null);
    const close_notify = [_]u8{ 0x01, 0x00 }; // warning, close_notify
    const close_rec = try client_tx.encrypt(.alert, &close_notify, &wire_buf);
    @memcpy(rx_buf[0..close_rec.len], close_rec);
    try testing.expectEqual(
        Event.closed,
        try server.handleRecord(rx_buf[0..close_rec.len], &out),
    );
    try testing.expect(server.lastPeerAlert() == null);

    const fatal = [_]u8{ 0x02, 0x0a }; // fatal, unexpected_message
    const fatal_rec = try client_tx.encrypt(.alert, &fatal, &wire_buf);
    @memcpy(rx_buf[0..fatal_rec.len], fatal_rec);
    try testing.expectError(error.PeerAlert, server.handleRecord(rx_buf[0..fatal_rec.len], &out));
    try testing.expectEqual(
        @as(?alert.Alert, .{ .level = .fatal, .description = .unexpected_message }),
        server.lastPeerAlert(),
    );
}

// RFC 8446 §5.1 — a zero-length encrypted handshake record during fragment
// reassembly is rejected and clears the fragment state.
test "handleRecord: zero-length handshake during KeyUpdate reassembly is rejected" {
    var server = try connectedTestServer();
    defer server.deinit();
    var client_tx = try server.rx.clone();
    defer client_tx.deinit();

    const ku_type = @backingInt(HandshakeType.key_update);
    var wire_buf: [64]u8 = undefined;
    const wire = try client_tx.encrypt(.handshake, &[_]u8{ku_type}, &wire_buf);
    var out: [256]u8 = undefined;
    var rx_buf: [512]u8 = undefined;
    @memcpy(rx_buf[0..wire.len], wire);
    _ = try server.handleRecord(rx_buf[0..wire.len], &out);
    try testing.expectEqual(@as(usize, 1), server.ku_frag.len);

    const empty_wire = try client_tx.encrypt(.handshake, "", &wire_buf);
    @memcpy(rx_buf[0..empty_wire.len], empty_wire);
    try testing.expectError(
        error.UnexpectedMessage,
        server.handleRecord(rx_buf[0..empty_wire.len], &out),
    );
    try testing.expectEqual(@as(usize, 0), server.ku_frag.len);
}

// RFC 8446 §4.1.2 — the 3-byte handshake message body-length field is
// attacker-controlled. A body_len of 0xFFFFFF must be rejected by the
// `total > buffer.len` bounds check, not overflow u24 arithmetic before it.
// Regression for the #72 narrow-arithmetic class (audit S6, site 1):
// line ~1467 evaluated `handshake_header_len + body_len` in u24.
test "handleRecord: ClientHello body_len 0xFFFFFF rejected without overflow (fast path)" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var out: [64]u8 = undefined;
    // 16 03 03 00 04 = handshake record, 4-byte body.
    // 01 FF FF FF = ClientHello, body length 0xFFFFFF (overflows u24 when
    // added to the 4-byte header before the bounds check).
    var rec = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x04, 0x01, 0xFF, 0xFF, 0xFF };
    try testing.expectError(error.IncompleteRecord, hs.handleRecord(&rec, &out));
}

// RFC 8446 §4.1.2, §5.1 — the split-header reassembly path assembles the
// 4-byte handshake header across records, then computes the expected total
// from the assembled body_len. A body_len of 0xFFFFFF must be rejected by
// the `ch_expected > buffer.len` check, not overflow u24 at the addition.
// Regression for the #72 narrow-arithmetic class (audit S6, site 2):
// line ~1423 evaluated `handshake_header_len + body_len_assembled` in u24.
test "handleRecord: split-header reassembly body_len 0xFFFFFF rejected without overflow" {
    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    defer hs.deinit();
    var reassembly: [1024]u8 = undefined;
    hs.useHandshakeBuffer(&reassembly);
    var out: [256]u8 = undefined;

    // Record 1: 3 bytes of the handshake header (type + first 2 len bytes).
    // body.len < handshake_header_len → buffered, ch_expected stays 0.
    var rec1 = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x03, 0x01, 0xFF, 0xFF };
    try testing.expectEqual(Event.none, try hs.handleRecord(&rec1, &out));
    try testing.expectEqual(@as(usize, 0), hs.ch_expected);

    // Record 2: final header byte 0xFF → assembled header 01 FF FF FF,
    // body_len_assembled = 0xFFFFFF. The addition must not overflow u24.
    var rec2 = [_]u8{ 0x16, 0x03, 0x03, 0x00, 0x01, 0xFF };
    try testing.expectError(error.IncompleteRecord, hs.handleRecord(&rec2, &out));
}

// #81 — same contract as the client: the ClientHello reassembly buffer is lent,
// so `deinit` zeroes its own inline secrets and leaves this alone.
test "deinit leaves caller-owned buffers to the caller" {
    var reassembly: [ch_reassembly_buffer_size]u8 = @splat(0xc7);

    var hs: ServerHandshake = .init(.{}, try testConfig(.generate()));
    hs.useHandshakeBuffer(&reassembly);
    hs.deinit();

    try testing.expect(mem.allEqual(u8, &reassembly, 0xc7));
}

// Wire goldens for the record path, captured before the record layer is
// extracted into an adapter. Any refactor of the handshake must leave these
// bytes unchanged; that is the point of committing them.
//
// Coverage limit: the authenticated server flight and the client Finished are
// not here. ECDSA signing is randomized, so those records are not reproducible
// byte for byte; RFC 8448 §3 and the OpenSSL interop suite cover them. What is
// pinned here is everything a refactor can break silently: ClientHello
// framing, ServerHello framing, the handshake-key flight (via the anonymous
// flight), and a handshake-key alert.
test "wire goldens: record output for a deterministic handshake" {
    const client_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x51)));
    const server_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x52)));

    var client_keypairs: KeyPairs = try .init(client_keypair);
    client_keypairs.p256 = try .generateDeterministic(.init(@splat(0x53)));
    var client: ClientHandshake = .init(.{
        .keypairs = client_keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    client.policy.insecure_no_chain_anchor = true;

    var cbuf: [4096]u8 = undefined;
    var sbuf: [4096]u8 = undefined;

    const offers_x25519 = comptime root.capabilities.supportsGroup(.client, .x25519);
    const ch = try client.start(&cbuf);
    client.completeWrite();
    try expectHex(ch, if (offers_x25519) golden_client_hello else golden_client_hello_p256);

    var server_config = try testConfig(server_keypair);
    server_config.keypairs.p256 = try .generateDeterministic(.init(@splat(0x54)));
    var server: ServerHandshake = .init(.{}, server_config);
    defer server.deinit();

    const sh = try server.acceptClientHello(ch, &sbuf);
    try expectHex(sh, if (offers_x25519) golden_server_hello else golden_server_hello_p256);

    const flight = try server.sendAnonymousFlightForTest(&sbuf);
    try expectHex(flight, if (offers_x25519) golden_server_flight else golden_server_flight_p256);

    const al = try server.sendAlert(.close_notify, &sbuf);
    try expectHex(al, if (offers_x25519) golden_alert else golden_alert_p256);
}

fn expectHex(actual: []const u8, comptime expected_hex: []const u8) !void {
    var buf: [expected_hex.len / 2]u8 = undefined;
    const expected = try std.fmt.hexToBytes(&buf, expected_hex);
    try testing.expectEqualSlices(u8, expected, actual);
}

const golden_client_hello =
    "16030300df010000db0303000000000000000000000000000000000000000000" ++
    "0000000000000000000000000006130113021303010000ac002b000302030400" ++
    "0a00060004001d0017000d000a00080403050308040805003200140012040105" ++
    "010601040305030804080508060807002d000201010033006b0069001d0020ad" ++
    "908a8a708aca07588cda7c4ed3e44d4966a80a9abb2f1e4bbac53c67414e3400" ++
    "17004104d797737d4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72" ++
    "d5165f9308da9652224eaf39f459098b545d520900d372da6e73cf33c4032a82" ++
    "64e7bae4";

const golden_server_hello =
    "160303005a02000056030300000000000000000000000000000000000000000000000000" ++
    "0000000000000000130100002e00330024001d0020f68b05ba03f7185e1ba88878682f8d" ++
    "d0b15158f6050889c9481d79c2d7d2fa07002b00020304";

const golden_server_flight =
    "170303003b4abae78be13a937fb3e3615393c9578c83eb6c9c46fb5c5ca3723e" ++
    "21174126d9d5f08717e22d8f31f29b348a34d9bbfc5286b16248610e71c48cb7";

const golden_alert =
    "17030300139e335ac86b4345cd6a3f057bca14ad5a75ed64";

const golden_client_hello_p256 =
    "16030300b7010000b30303000000000000000000000000000000000000000000" ++
    "00000000000000000000000000041301130201000086002b0003020304000a00" ++
    "0400020017000d000a0008040305030804080500320014001204010501060104" ++
    "0305030804080508060807002d000201010033004700450017004104d797737d" ++
    "4081542dfe111a9a6cba6a52e91118f27a814f8e831e8f72d5165f9308da9652" ++
    "224eaf39f459098b545d520900d372da6e73cf33c4032a8264e7bae4";

const golden_server_hello_p256 =
    "160303007b020000770303000000000000000000000000000000000000000000" ++
    "000000000000000000000000130100004f0033004500170041042c2bad3ccb8d" ++
    "89257282c1b82b0d4016f19c3f5d32c1f8907c943df795472e312dc827c92b69" ++
    "d030230da8a212793e13209e48d5e6de1d218fd9cd2bae83dfed002b00020304";

const golden_server_flight_p256 =
    "170303003bd488966a4d280cfdd6569e0cc8f1bd29aa4b3094ce3bbbd361f733" ++
    "31f45640176b8a341742028449c8b061ca6db797cccfb3fa1b88a1d25d288d64";

const golden_alert_p256 =
    "17030300138963c91c515f783cfe746ab154fe14c7e221fd";
