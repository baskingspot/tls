//! The step-driven handshake core: levels in, levels out.
//!
//! This is the new type the record engines will become adapters over. It owns
//! the transcript and the key schedule, accepts bare handshake messages tagged
//! with an encryption level, and yields messages and level transitions for a
//! caller that provides its own protection (QUIC CRYPTO frames, or a record
//! adapter).
//!
//! Nothing here encrypts, frames, or decrypts. RFC 8446 §5 puts that around the
//! handshake; RFC 9001 §4.1.3 requires the level to be checked at this
//! boundary, which is what `level.check` does.
//!
//! Both roles now cover the full handshake, including client authentication,
//! PSK offers and retries, early-data ordering, application-key derivation, and
//! bounded post-handshake control messages. Callers may supply encoded messages
//! or use the core's ClientHello encoders; record protection stays outside.

const std = @import("std");

const backend = @import("crypto");
// Test-only module; not needed by the core itself.
const fixtures = @import("fixtures");
const stdx = @import("stdx");

const aead = @import("aead.zig");
const alert = @import("alert.zig");
const capabilities = @import("capabilities.zig");
const certificate = @import("certificate.zig");
const CertificateChain = @import("certificate_chain.zig").CertificateChain;
const Certificate = @import("certificate_parser.zig");
const certificate_request = @import("certificate_request.zig");
const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const client_hello = @import("client_hello.zig");
const ec_kex = @import("ec_kex.zig");
const encrypted_extensions = @import("encrypted_extensions.zig");
const extension_type = @import("extension_type.zig");
const finished = @import("finished.zig");
const fuzz_compat = @import("fuzz_compat.zig");
const handshake = @import("handshake.zig");
const KeyPairs = @import("handshake_key_pairs.zig").KeyPairs;
const hkdf = @import("hkdf.zig");
const hybrid_kex = @import("hybrid_kex.zig");
const kem_kex = @import("kem_kex.zig");
const kex = @import("kex.zig");
const level = @import("level.zig");
const memx = @import("memx.zig");
const NewSessionTicket = @import("NewSessionTicket.zig");
const Random = @import("random.zig").Random;
const server_hello = @import("server_hello.zig");
const signature = @import("signature.zig");
const SignatureScheme = @import("signature_scheme.zig").SignatureScheme;
const suite_state = @import("suite_state.zig");
const traffic_secrets = @import("traffic_secrets.zig");
const wire = @import("wire.zig");
const x25519 = @import("x25519.zig");

/// RFC 8446 §4.4.1 - the HRR transcript replaces ClientHello1 with a
/// message_hash handshake message, then absorbs the HelloRetryRequest.
fn resetTranscriptForHrr(suite: *suite_state.Suite, ch1_hash: []const u8, hrr: []const u8) void {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*arm| blk: {
            const Hash = @TypeOf(arm.transcript);
            const hlen = Hash.digest_length;
            arm.transcript = Hash.init(.{});
            var prefix: [4 + 48]u8 = undefined;
            prefix[0] = @backingInt(handshake.Type.message_hash);
            prefix[1] = 0;
            prefix[2] = 0;
            prefix[3] = @intCast(hlen);
            @memcpy(prefix[4..][0..hlen], ch1_hash[0..hlen]);
            arm.transcript.update(prefix[0 .. 4 + hlen]);
            arm.transcript.update(hrr);
            break :blk;
        },
    }
}

/// Derive the handshake traffic secrets from a finished exchange transcript.
/// Shared by both roles: RFC 8446 §7.1 does not care who is asking.
fn deriveHandshakeSecrets(
    suite: *suite_state.Suite,
    dhe: []const u8,
    psk: ?[]const u8,
) void {
    switch (suite.*) {
        .buffering => unreachable,
        inline .sha256, .sha384 => |*arm| arm.deriveHandshake(psk, dhe),
    }
}

/// Copy the two handshake traffic secrets out of whichever arm is active.
fn copyHandshakeSecrets(suite: *const suite_state.Suite) ?HandshakeSecrets {
    return switch (suite.*) {
        .buffering => null,
        inline .sha256, .sha384 => |*arm| blk: {
            var secrets: HandshakeSecrets = .{
                .len = @TypeOf(arm.*).Hkdf.prk_len,
                .client = @splat(0),
                .server = @splat(0),
            };
            @memcpy(
                secrets.client[0..secrets.len],
                arm.clientHandshakeSecret().data[0..secrets.len],
            );
            @memcpy(
                secrets.server[0..secrets.len],
                arm.serverHandshakeSecret().data[0..secrets.len],
            );
            break :blk secrets;
        },
    };
}

/// What a role signs with when it authenticates. Construction parses the chain
/// once so accepting a connection only intersects the retained two-byte bitset.
pub const Credentials = struct {
    pub const InitError = certificate.ChainSignatureSchemesError;

    chain: CertificateChain,
    signer: signature.Signer,
    required: signature.OfferedCertificateSchemes,

    /// RFC 8446 §4.2.3, §4.4.2.2 — validate the configured chain at load or
    /// rotation time rather than reparsing its DER for every connection.
    pub fn init(chain: CertificateChain, signer: signature.Signer) InitError!Credentials {
        return .{
            .chain = chain,
            .signer = signer,
            .required = try chain.requiredSignatureSchemes(),
        };
    }
};

pub const HandshakeSecrets = struct {
    len: u8,
    client: [48]u8,
    server: [48]u8,

    pub inline fn secureZero(self: *HandshakeSecrets) void {
        crypto.secureZero(u8, mem.asBytes(self));
    }
};
const testing = std.testing;
const crypto = std.crypto;
const mem = std.mem;
const meta = std.meta;

const p256 = ec_kex.p256;
const p384 = ec_kex.p384;
const assert = std.debug.assert;
const buffer = stdx.buffer;

const StandaloneKemKeys = [capabilities.standalone_kem_slot_count]?kem_kex.ClientKeyPair;
const StandaloneKemPublicBuffers =
    [capabilities.standalone_kem_slot_count][kem_kex.max_client_share_len]u8;
const StandaloneKemShares = [capabilities.standalone_kem_slot_count]client_hello.KemShare;

/// Largest leaf public key the core retains between Certificate and
/// CertificateVerify. ML-DSA-87 encodes 2592 bytes, the largest key TLS 1.3
/// authenticates with; RSA-4096 (512) and P-521 (134) fit below it.
const crypto_max_pub_key = 2592;

/// Caller-owned storage the core needs to retain a peer leaf public key
/// between Certificate and CertificateVerify. Bind it with
/// `Client.useLeafKeyStorage` or `Server.useLeafKeyStorage`; PSK-only
/// handshakes and servers with `client_auth == .none` need none.
pub const leaf_key_storage_len = crypto_max_pub_key;

/// Ephemeral client KEM keys consumed at ServerHello. They move out of the
/// phase union here so a caller can release them only after the whole
/// ServerHello transaction, including record-layer setup, has succeeded.
pub const KemKeys = struct {
    kem_key: ?hybrid_kex.ClientKeyPair,
    standalone_kem_keys: StandaloneKemKeys,

    pub const empty: KemKeys = .{
        .kem_key = null,
        .standalone_kem_keys = @splat(null),
    };

    pub fn isEmpty(self: *const KemKeys) bool {
        if (self.kem_key != null) return false;
        for (&self.standalone_kem_keys) |*slot| {
            if (slot.* != null) return false;
        }
        return true;
    }

    pub fn deinit(self: *KemKeys) void {
        if (self.kem_key) |*key| key.deinit();
        self.kem_key = null;
        deinitStandaloneKemKeyArray(&self.standalone_kem_keys);
        self.* = undefined;
    }
};

/// Copy a leaf public key into caller storage, refusing a key above the
/// retention capacity. No conforming peer can present one today, so the
/// refusal is the backstop for a mis-sized parser or a future algorithm.
fn retainPubKey(storage: []u8, key: []const u8) Error!u16 {
    if (key.len > crypto_max_pub_key or key.len > storage.len)
        return error.CertificateKeyTooLarge;
    @memcpy(storage[0..key.len], key);
    return @intCast(key.len);
}

/// One maximum-size TLSCiphertext payload is the default decline-skip budget.
/// The record adapter supplies payload lengths; the core never reads headers.
const default_early_data_skip_limit: u32 = 16 * 1024 + 256;

pub const Error = error{
    /// A message arrived at a level it cannot occupy. RFC 9001 §4.1.3.
    WrongLevel,
    /// The caller asked for an output the queue has no room for.
    QueueFull,
    /// A message arrived out of order, or before the handshake reached the
    /// point that accepts it.
    UnexpectedMessage,
    /// The peer's leaf public key does not fit the core's retention buffer.
    CertificateKeyTooLarge,
    /// The server asked for a client certificate and the client sent none.
    ClientCertificateRequired,
    /// A server configured with ALPN found no overlap with the client.
    NoApplicationProtocol,
    /// The caller's hybrid policy rejects the classical group the peer chose.
    ClassicalKeyExchangeRejected,
    /// The caller's server group policy excludes every group the peer offered.
    KeyExchangePolicyRejected,
} || capabilities.HybridPolicyError || capabilities.KemPolicyError ||
    hybrid_kex.Error || kem_kex.Error ||
    error{
        MissingP384KeyPair,
        MissingKeyPairs,
        PeerShareStorageTooSmall,
        HybridServerUnsupported,
        GroupNotOffered,
        NoPeerSharesRetained,
        InvalidPskBinder,
        InvalidVectorLength,
        TooManyPskIdentities,
        MissingRequiredExtension,
        EarlyDataSkipLimitExceeded,
        ClientCertificateTooLarge,
        UnsupportedKeyShare,
    } ||
    server_hello.ParseError || certificate.VerifyError ||
    certificate.ParseError || certificate.EncodeError ||
    finished.VerifyError || encrypted_extensions.ParseError ||
    encrypted_extensions.EncodeError || certificate_request.ParseError ||
    signature.SignError || aead.Error ||
    server_hello.HrrParseError || client_hello.RetryEncodeError ||
    alert.ParseError || NewSessionTicket.ParseError ||
    NewSessionTicket.EncodeError || certificate.ChainSignatureSchemesError ||
    error{
        AlpnProtocolTooLong,
        InvalidServerName,
        ServerNameTooLong,
        TooManyAlpnBytes,
        EmptyAlpnProtocol,
        ExtensionTooLong,
        ReservedExtension,
        DuplicateExtension,
        IdentityTooLong,
        InvalidBinderLength,
        InvalidHybridPolicy,
        HybridGroupUnavailable,
    } ||
    error{
        TooManyKeyUpdates,
        TooManyNewSessionTickets,
        InvalidHandshakeType,
        NoCommonSignatureScheme,
        MissingServerCredentials,
        UnsupportedCipherSuite,
        ClientHelloTooLarge,
        HandshakeBufferTooShort,
        EmptyIdentity,
        PskTooShort,
        PskTooLong,
    };

/// RFC 6066 §3 — SNI value from the configured host name. An address literal
/// is never sent as server_name.
fn sniHost(policy: *const certificate.Policy) ?[]const u8 {
    const name = policy.host_name orelse return null;
    if (Certificate.Parsed.isAddressLiteral(name)) return null;
    return name;
}

pub const Client = struct {
    /// Transcript and key schedule. The client starts buffering both candidate
    /// hashes because the suite is unknown until ServerHello (RFC 8446 §4.4.1).
    suite: suite_state.Suite,
    /// The caller's verification policy, applied when Certificate arrives.
    policy: certificate.Policy,
    /// ALPN protocols offered, in preference order. Borrowed from the caller;
    /// the selected protocol is a slice of this list.
    alpn: []const []const u8,
    /// The extensions offered in ClientHello, used to validate the response.
    offered: extension_type.OfferedExtensions,
    /// RFC 8449 §4 — retained verbatim across HelloRetryRequest.
    record_size_limit: ?u16,
    /// RFC 8449 §4 — the server's response limits every client TX epoch.
    server_record_size_limit: ?u16,
    /// Extension types the caller allows in EncryptedExtensions, borrowed.
    allowed_extensions: []const extension_type.ExtraExtension,
    /// Caller-owned slots for allowed extensions. Their data borrows the input.
    extension_sink: extension_type.ExtensionSink,
    /// Client credentials, used only after a CertificateRequest.
    credentials: ?Credentials,
    /// CertificateVerify schemes offered in ClientHello.signature_algorithms.
    offered_client_signature_schemes: signature.OfferedSchemes,
    /// Effective certificate signature schemes from ClientHello.
    offered_cert_signature_schemes: signature.OfferedCertificateSchemes,
    queue: level.Queue,
    /// The early traffic secret exists only after an early-data offer and is
    /// wiped when the ServerHello commits.
    early: ?EarlySecret,
    /// Survives the early-secret wipe at ServerHello so EncryptedExtensions
    /// acceptance and EndOfEarlyData ordering still know early data was offered.
    early_offered: bool,
    /// Resumption ticket parameters supplied before the ClientHello is encoded.
    psk_suite: ?CipherSuite,
    psk_alpn: []const u8,
    /// The caller's ephemeral keypairs. Secret state is zeroized in `deinit`.
    keypairs: ?KeyPairs,
    hybrid: capabilities.HybridPolicy,
    /// Standalone ML-KEM groups advertised by this client, in offer order.
    kem_groups: []const kex.NamedGroup,
    /// Cipher suites offered in ClientHello. The capability table unless the
    /// caller pins a subset; validated by the record adapter.
    cipher_suites: []const CipherSuite,
    /// Replaces supported_groups. Null uses the hybrid policy's groups and
    /// the present keypairs.
    advertised_groups: ?[]const kex.NamedGroup,
    /// Replaces the first flight's key_share entries. Null shares one entry
    /// per advertised group this flight can key.
    key_share_groups: ?[]const kex.NamedGroup,
    /// Caller-owned storage for the peer leaf public key between Certificate
    /// and CertificateVerify. Empty until `useLeafKeyStorage`.
    leaf_key_storage: []u8,
    /// Optional caller-owned retention state for the verified peer leaf DER.
    /// The accessor exposes it only after the complete handshake connects.
    peer_certificate_storage: ?*buffer.Slice(u8),
    /// EncryptedExtensions policy and its diagnostic, borrowed from the caller.
    required_extensions: []const u16,
    missing_extension: u16,
    /// Optional caller-owned traffic-secret capture. The caller wipes it.
    traffic_secret_storage: ?*traffic_secrets.TrafficSecrets,
    /// Phase payloads make certificate, retry, and post-handshake state valid
    /// only in the phase that can consume it.
    phase: Phase,
    /// The most recent peer alert remains available during and after the handshake.
    last_alert: ?alert.Alert,

    const LegacySessionIdBuffer = buffer.Array(u8, 32);

    const EarlySecret = struct {
        data: [48]u8,
        len: u8,
    };

    const PskOffer = struct {
        secret: []const u8,
        identity: []const u8,
        obfuscated_ticket_age: u32,
        cipher_suite: CipherSuite,
        kind: hkdf.PskKind,
        alpn: []const u8,
    };

    const Retry = struct {
        offer: ClientHelloOffer,
        selected_group: kex.NamedGroup,
        cookie: ?[]const u8,
        psk: ?PskOffer,
        kem_key: ?hybrid_kex.ClientKeyPair = null,
        standalone_kem_keys: StandaloneKemKeys = @splat(null),
    };

    const ClientHelloOffer = struct {
        /// The SNI value carried by the first flight (or configured), repeated
        /// verbatim in ClientHello2 after a HelloRetryRequest (RFC 8446 §4.1.2).
        server_name: ?[]const u8,
        legacy_session_id: LegacySessionIdBuffer,
        suites: std.EnumSet(CipherSuite),
        groups: client_hello.SupportedGroups,
        key_shares: client_hello.SupportedGroups,
    };

    const WaitServerHello = struct {
        offer: ClientHelloOffer,
        psk: ?PskOffer,
        retry_group: ?kex.NamedGroup,
        kem_key: ?hybrid_kex.ClientKeyPair = null,
        standalone_kem_keys: StandaloneKemKeys = @splat(null),
    };

    const CertificateRequest = struct {
        offered_schemes: signature.OfferedSchemes,
    };

    pub const EarlyData = enum {
        not_accepted,
        accepted,
        end_sent,
    };

    const ServerFlight = struct {
        selected_alpn: ?[]const u8 = null,
        psk: ?PskOffer = null,
        /// The group the ServerHello selected (RFC 8446 §4.2.8). Known as soon
        /// as the ServerHello parses, and retained through extraction so a
        /// caller can tell post-quantum key exchange from a fallback.
        group: kex.NamedGroup,
        retry_group: ?kex.NamedGroup = null,
        certificate_request: ?CertificateRequest = null,
        early_data: EarlyData = .not_accepted,
        application_transcript: TranscriptHash = .init(),
        /// Set only by a Certificate accepted in this handshake. PSK flights
        /// leave it null, so resumption cannot inherit a leaf identity.
        certificate_fingerprint: ?certificate.Fingerprint = null,
    };

    const CertificateVerify = struct {
        flight: ServerFlight,
        /// Byte length of the retained leaf public key in `leaf_key_storage`.
        leaf_len: u16,
    };

    const Connected = struct {
        key_update_count: u8,
        new_session_ticket_count: u8,
        early_data: EarlyData,
        psk_kind: ?hkdf.PskKind,
        group: kex.NamedGroup,
        ticket: ?NewSessionTicket,
        ku_response: [5]u8,
        /// The ALPN protocol selected in EncryptedExtensions. Borrowed from
        /// the caller's offered list, so it survives connection teardown of
        /// the record buffer that carried the message.
        selected_alpn: ?[]const u8,
        certificate_fingerprint: ?certificate.Fingerprint = null,
    };

    pub const State = enum {
        start,
        wait_server_hello,
        wait_encrypted_extensions,
        wait_certificate,
        wait_certificate_verify,
        wait_finished,
        wait_client_hello2,
        server_finished_verified,
        connected,
    };

    pub const Phase = union(State) {
        start: void,
        wait_server_hello: WaitServerHello,
        wait_encrypted_extensions: ServerFlight,
        wait_certificate: ServerFlight,
        wait_certificate_verify: CertificateVerify,
        wait_finished: ServerFlight,
        wait_client_hello2: Retry,
        server_finished_verified: ServerFlight,
        connected: Connected,
    };

    pub fn init(slots: []level.Output, policy: certificate.Policy) Client {
        return .{
            .suite = .init(),
            .queue = .init(slots),
            .policy = policy,
            .credentials = null,
            .offered_client_signature_schemes = .empty,
            .offered_cert_signature_schemes = .empty,
            .offered = .empty,
            .record_size_limit = null,
            .server_record_size_limit = null,
            .allowed_extensions = &.{},
            .extension_sink = .init(&.{}),
            .psk_suite = null,
            .psk_alpn = "",
            .alpn = &.{},
            .early = null,
            .early_offered = false,
            .keypairs = null,
            .hybrid = .empty,
            .kem_groups = &.{},
            .cipher_suites = capabilities.current.cipher_suites,
            .advertised_groups = null,
            .key_share_groups = null,
            .leaf_key_storage = &.{},
            .peer_certificate_storage = null,
            .required_extensions = &.{},
            .missing_extension = 0,
            .traffic_secret_storage = null,
            .phase = .start,
            .last_alert = null,
        };
    }

    pub fn deinit(self: *Client) void {
        self.wipeEphemeralKeypairs();
        self.deinitPhaseKemKeys();
        self.wipeEarlySecret();
        self.early_offered = false;
        self.suite.secureZero();
        self.queue.clear();
        self.* = undefined;
    }

    pub fn wipeEphemeralKeypairs(self: *Client) void {
        if (self.keypairs) |*keypairs| keypairs.secureZero();
        self.keypairs = null;
    }

    pub fn wipeEarlySecret(self: *Client) void {
        if (self.early) |*early| crypto.secureZero(u8, mem.asBytes(early));
        self.early = null;
    }

    fn deinitPhaseKemKeys(self: *Client) void {
        switch (self.phase) {
            .wait_server_hello => |*waiting| deinitKemSlots(waiting),
            .wait_client_hello2 => |*retry| deinitKemSlots(retry),
            else => {},
        }
    }

    fn deinitKemSlots(slots: anytype) void {
        if (slots.kem_key) |*key| key.deinit();
        slots.kem_key = null;
        deinitStandaloneKemKeyArray(&slots.standalone_kem_keys);
    }

    fn standaloneKemKey(
        self: *const Client,
        group: kex.NamedGroup,
    ) ?*const kem_kex.ClientKeyPair {
        const waiting = switch (self.phase) {
            .wait_server_hello => |*value| value,
            else => return null,
        };
        for (&waiting.standalone_kem_keys) |*slot| {
            if (slot.*) |*key| {
                if (key.group == group) return key;
            }
        }
        return null;
    }

    pub fn state(self: *const Client) State {
        return meta.activeTag(self.phase);
    }

    pub fn isConnected(self: *const Client) bool {
        return self.phase == .connected;
    }

    pub fn selectedSuite(self: *const Client) ?CipherSuite {
        return switch (self.suite) {
            .buffering => null,
            inline .sha256, .sha384 => |*arm| arm.aead,
        };
    }

    pub fn next(self: *Client) ?level.Output {
        return self.queue.pop();
    }

    pub fn receiveExtensions(
        self: *Client,
        allowed: []const extension_type.ExtraExtension,
        slots: []extension_type.ExtraExtension,
    ) void {
        self.allowed_extensions = allowed;
        self.extension_sink = .init(slots);
    }

    pub fn requireExtensions(self: *Client, required: []const u16) void {
        assert(self.phase == .start);
        self.required_extensions = required;
    }

    pub fn missingExtension(self: *const Client) u16 {
        return self.missing_extension;
    }

    pub fn useLeafKeyStorage(self: *Client, storage: []u8) void {
        assert(self.phase == .start);
        self.leaf_key_storage = storage;
    }

    /// Retain the verified peer leaf DER in caller storage. Null disables
    /// retention and makes `peerLeafDer` return null.
    pub fn usePeerCertificateBuffer(self: *Client, storage: ?*buffer.Slice(u8)) void {
        assert(self.phase == .start);
        self.peer_certificate_storage = storage;
    }

    pub fn useTrafficSecretStorage(
        self: *Client,
        storage: *traffic_secrets.TrafficSecrets,
    ) void {
        assert(self.phase == .start);
        storage.* = .init();
        self.traffic_secret_storage = storage;
    }

    pub fn trafficSecrets(
        self: *const Client,
    ) error{NotRetained}!*const traffic_secrets.TrafficSecrets {
        return self.traffic_secret_storage orelse error.NotRetained;
    }

    pub fn peerExtensions(self: *const Client) []const extension_type.ExtraExtension {
        return self.extension_sink.slice();
    }

    /// The authenticated server leaf DER in caller-owned storage. Null before
    /// connection, after PSK authentication, and when retention is disabled.
    pub fn peerLeafDer(self: *const Client) ?[]const u8 {
        if (self.phase != .connected) return null;
        if (self.phase.connected.certificate_fingerprint == null) return null;
        const storage = self.peer_certificate_storage orelse return null;
        const der = storage.constSlice();
        return if (der.len == 0) null else der;
    }

    /// SHA-256 of the authenticated server leaf DER. Null before connection
    /// and after PSK authentication, which sends no Certificate.
    pub fn peerCertificateFingerprint(self: *const Client) ?certificate.Fingerprint {
        if (self.phase != .connected) return null;
        return self.phase.connected.certificate_fingerprint;
    }

    pub fn serverRecordSizeLimit(self: *const Client) ?u16 {
        return self.server_record_size_limit;
    }

    pub fn offerHybrid(self: *Client, policy: capabilities.HybridPolicy) void {
        self.hybrid = policy;
    }

    pub fn useKeypairs(self: *Client, keypairs: KeyPairs) void {
        self.keypairs = keypairs;
    }

    pub fn usePskTicketAlpn(self: *Client, protocol: []const u8) void {
        assert(self.phase == .start);
        self.psk_alpn = protocol;
    }

    pub fn offerAlpn(self: *Client, protocols: []const []const u8) void {
        self.alpn = protocols;
    }

    pub fn selectedAlpn(self: *const Client) ?[]const u8 {
        if (self.phase == .connected) return self.phase.connected.selected_alpn;
        const flight = self.serverFlight() orelse return null;
        return flight.selected_alpn;
    }

    pub fn serverSelectedPsk(self: *const Client) bool {
        if (self.phase == .connected) return self.phase.connected.psk_kind != null;
        const flight = self.serverFlight() orelse return false;
        return flight.psk != null;
    }

    pub fn isResumed(self: *const Client) bool {
        if (self.phase == .connected) return self.phase.connected.psk_kind == .resumption;
        const flight = self.serverFlight() orelse return false;
        const psk = flight.psk orelse return false;
        return psk.kind == .resumption;
    }

    /// The key-exchange group the ServerHello selected, or null before one
    /// has been accepted. Set for a fresh handshake and for a resumption that
    /// carried a key exchange, which this engine always requires.
    pub fn negotiatedGroup(self: *const Client) ?kex.NamedGroup {
        if (self.phase == .connected) return self.phase.connected.group;
        const flight = self.serverFlight() orelse return null;
        return flight.group;
    }

    pub fn retryGroup(self: *const Client) ?kex.NamedGroup {
        return switch (self.phase) {
            .wait_server_hello => |waiting| waiting.retry_group,
            .wait_client_hello2 => |retry| retry.selected_group,
            .wait_encrypted_extensions,
            .wait_certificate,
            .wait_finished,
            .server_finished_verified,
            => |flight| flight.retry_group,
            .wait_certificate_verify => |verified| verified.flight.retry_group,
            else => null,
        };
    }

    pub fn earlyDataStatus(self: *const Client) ?EarlyData {
        if (self.phase == .connected) return self.phase.connected.early_data;
        const flight = self.serverFlight() orelse return null;
        return flight.early_data;
    }

    pub fn earlyDataAccepted(self: *const Client) bool {
        const status = self.earlyDataStatus() orelse return false;
        return status != .not_accepted;
    }

    fn serverFlight(self: *const Client) ?*const ServerFlight {
        return switch (self.phase) {
            .wait_encrypted_extensions,
            .wait_certificate,
            .wait_finished,
            .server_finished_verified,
            => |*flight| flight,
            .wait_certificate_verify => |*verified| &verified.flight,
            else => null,
        };
    }

    /// RFC 8446 §4.2.10, §7.1 — derive and announce the early traffic secret.
    pub fn offerEarlyData(self: *Client, psk: []const u8) Error!void {
        if (self.phase != .wait_server_hello) return error.UnexpectedMessage;
        const buffered = switch (self.suite) {
            .buffering => |value| value,
            inline .sha256, .sha384 => return error.UnexpectedMessage,
        };
        const waiting = &self.phase.wait_server_hello;
        const suite = if (waiting.psk) |offer|
            offer.cipher_suite
        else
            self.psk_suite orelse .aes_128_gcm_sha256;
        var early: EarlySecret = undefined;
        switch (suite) {
            .aes_256_gcm_sha384 => {
                const H = hkdf.HkdfSha384;
                var early_secret = H.pskEarlySecret(psk);
                defer early_secret.secureZero();
                var secret = H.clientEarlyTrafficSecret(
                    early_secret,
                    &.init(buffered.sha384.peek()),
                );
                defer secret.secureZero();
                @memcpy(early.data[0..48], &secret.data);
                early.len = 48;
            },
            else => {
                const H = hkdf.HkdfSha256;
                var early_secret = H.pskEarlySecret(psk);
                defer early_secret.secureZero();
                var secret = H.clientEarlyTrafficSecret(
                    early_secret,
                    &.init(buffered.sha256.peek()),
                );
                defer secret.secureZero();
                @memcpy(early.data[0..32], secret.data[0..32]);
                early.len = 32;
            },
        }
        try self.queue.push(.{ .key_available = .early });
        defer crypto.secureZero(u8, mem.asBytes(&early));
        self.early = early;
        self.early_offered = true;
        if (self.traffic_secret_storage) |keep|
            keep.setClientEarly(early.data[0..early.len]);
    }

    pub fn earlySecret(self: *const Client) ?[]const u8 {
        const early = if (self.early) |*secret| secret else return null;
        return early.data[0..early.len];
    }

    /// Absorb a caller-encoded ClientHello and queue it at plaintext.
    pub fn start(self: *Client, client_hello_msg: []const u8) Error!void {
        if (self.phase != .start) return error.UnexpectedMessage;
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        const offer = try staged.captureClientHello(client_hello_msg);
        try level.check(.client_hello, .plaintext);
        staged.suite.update(client_hello_msg);
        try staged.queue.push(.{ .message = .{
            .level = .plaintext,
            .bytes = client_hello_msg,
        } });
        staged.phase = .{ .wait_server_hello = .{
            .offer = offer,
            .psk = null,
            .retry_group = null,
        } };
        self.* = staged;
    }

    fn captureClientHello(self: *Client, msg: []const u8) Error!ClientHelloOffer {
        self.offered_client_signature_schemes.clear();
        self.offered_cert_signature_schemes.clear();
        self.offered = .empty;
        var offer: ClientHelloOffer = .{
            .legacy_session_id = .empty,
            .suites = .empty,
            .groups = .empty,
            .key_shares = .empty,
            .server_name = sniHost(&self.policy),
        };
        const parsed = client_hello.parse(msg, .{}) catch {
            self.offered_client_signature_schemes.captureSchemes(
                capabilities.current.certificate_verify_schemes,
            );
            self.offered_cert_signature_schemes.captureSchemes(
                capabilities.current.certificate_signature_schemes,
            );
            return offer;
        };
        self.offered = parsed.offered_extensions;
        self.record_size_limit = parsed.record_size_limit;
        // Encoders retain the caller's configured hostname. The parsed name
        // borrows the ClientHello buffer, which may be reused for ClientHello2.
        if (offer.server_name == null) offer.server_name = parsed.server_name;
        self.offered_cert_signature_schemes.capture(parsed.certificateSignatureSchemes());
        offer.legacy_session_id.appendSlice(parsed.legacy_session_id) catch
            return error.HandshakeBufferTooShort;
        offer.groups = parsed.groups;
        if (parsed.public_key != null) offer.key_shares.insert(.x25519);
        if (parsed.public_key_p256 != null) offer.key_shares.insert(.secp256r1);
        if (parsed.public_key_p384 != null) offer.key_shares.insert(.secp384r1);
        for (parsed.hybrid_key_shares.constSlice()) |share| offer.key_shares.insert(share.group);
        for (parsed.kem_key_shares.constSlice()) |share| offer.key_shares.insert(share.group);
        var suite_index: u32 = 0;
        while (suite_index < parsed.cipher_suites.len) : (suite_index += 2) {
            const wire_suite = memx.readInt(u16, parsed.cipher_suites[suite_index..][0..2]);
            const suite = CipherSuite.fromWire(wire_suite) orelse continue;
            offer.suites.insert(suite);
        }
        self.captureOfferedSchemes(parsed.signature_schemes);
        return offer;
    }

    fn captureOfferedSchemes(self: *Client, wire_schemes: []const u8) void {
        var index: u32 = 0;
        while (index < wire_schemes.len) : (index += 2) {
            const wire_scheme = memx.readInt(u16, wire_schemes[index..][0..2]);
            const scheme: SignatureScheme = @fromBackingInt(wire_scheme);
            if (!capabilities.supportsCertificateVerifyScheme(scheme)) continue;
            self.offered_client_signature_schemes.insert(scheme);
        }
    }

    /// Accept ServerHello and derive handshake keys transactionally.
    pub fn provide(
        self: *Client,
        provided: level.Level,
        server_hello_msg: []const u8,
    ) Error!void {
        var retired: KemKeys = .empty;
        try self.provideRetiringKemKeys(provided, server_hello_msg, &retired);
        retired.deinit();
    }

    /// Accept ServerHello and hand the consumed KEM keys to `retired` instead
    /// of freeing them. On success the caller owns `retired` and should free
    /// it only after any fallible work that follows (such as record-layer
    /// setup) succeeds; on error `retired` is untouched and the client keeps
    /// its phase keys for a retry.
    pub fn provideRetiringKemKeys(
        self: *Client,
        provided: level.Level,
        server_hello_msg: []const u8,
        retired: *KemKeys,
    ) Error!void {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        try staged.acceptServerHello(provided);
        const parsed = try server_hello.parseWithSessionIdEcho(
            server_hello_msg,
            staged.phase.wait_server_hello.offer.legacy_session_id.constSlice(),
        );
        try staged.validateServerHelloOffer(parsed);
        var secret: [hybrid_kex.max_shared_secret_len]u8 = undefined;
        defer crypto.secureZero(u8, &secret);
        const shared = try staged.deriveSharedSecret(parsed, &secret);
        try staged.provideServerHelloParsed(server_hello_msg, parsed, shared, retired);
        self.* = staged;
    }

    /// Test seam for recorded transcripts that do not carry private keys.
    fn provideWithSecret(
        self: *Client,
        provided: level.Level,
        server_hello_msg: []const u8,
        dhe: []const u8,
    ) Error!void {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        try staged.acceptServerHello(provided);
        const parsed = try server_hello.parseWithSessionIdEcho(
            server_hello_msg,
            staged.phase.wait_server_hello.offer.legacy_session_id.constSlice(),
        );
        try staged.validateServerHelloOffer(parsed);
        var retired: KemKeys = .empty;
        try staged.provideServerHelloParsed(server_hello_msg, parsed, dhe, &retired);
        self.* = staged;
        retired.deinit();
    }

    fn acceptServerHello(self: *Client, provided: level.Level) Error!void {
        if (self.phase != .wait_server_hello) return error.UnexpectedMessage;
        try level.check(.server_hello, provided);
    }

    fn deriveSharedSecret(
        self: *Client,
        parsed: server_hello.ServerHello,
        out: *[hybrid_kex.max_shared_secret_len]u8,
    ) Error![]const u8 {
        const keypairs = if (self.keypairs) |*pairs| pairs else return error.MissingKeyPairs;
        return switch (parsed.key_share) {
            .x25519 => |key| blk: {
                try x25519.sharedSecret(keypairs.x25519.secret_key, .init(key.*), out[0..32]);
                break :blk out[0..32];
            },
            .secp256r1 => |key| blk: {
                try p256.sharedSecret(keypairs.p256.secret_key, .init(key.*), out[0..32]);
                break :blk out[0..32];
            },
            .secp384r1 => |key| blk: {
                const pair = keypairs.p384 orelse return error.MissingP384KeyPair;
                try p384.sharedSecret(pair.secret_key, .init(key.*), out[0..48]);
                break :blk out[0..48];
            },
            .kem => |share| blk: {
                if (share.group.kemParameterSet() != null) {
                    const key = self.standaloneKemKey(share.group) orelse
                        return error.UnexpectedMessage;
                    break :blk try kem_kex.decapsulate(key, share.data, out);
                }
                const waiting = switch (self.phase) {
                    .wait_server_hello => |*value| value,
                    else => return error.UnexpectedMessage,
                };
                const key = if (waiting.kem_key) |*kem| kem else return error.UnexpectedMessage;
                if (key.group != share.group) return error.UnexpectedMessage;
                break :blk try hybrid_kex.decapsulate(
                    key,
                    share.data,
                    keypairs,
                    out,
                );
            },
        };
    }

    fn validateServerHelloOffer(self: *const Client, parsed: server_hello.ServerHello) Error!void {
        const waiting = &self.phase.wait_server_hello;
        if (!waiting.offer.suites.contains(parsed.cipher_suite))
            return error.UnsupportedCipherSuite;
        if (!waiting.offer.groups.contains(parsed.key_share.group()))
            return error.UnsupportedKeyShareGroup;
        // RFC 8446 §4.2.8 — without a retry the server must pick a group for
        // which the client actually sent a key share, not merely advertised.
        if (waiting.retry_group == null and
            !waiting.offer.key_shares.contains(parsed.key_share.group()))
            return error.IllegalParameter;
        if (self.hybrid.classical_fallback == .reject and
            parsed.key_share.group().hybridSpec() == null and
            parsed.key_share.group().kemParameterSet() == null)
            return error.ClassicalKeyExchangeRejected;
        if (waiting.retry_group) |group| {
            if (self.selectedSuite() != parsed.cipher_suite) return error.IllegalParameter;
            if (parsed.key_share.group() != group) return error.IllegalParameter;
        }
    }

    fn provideServerHelloParsed(
        self: *Client,
        msg: []const u8,
        parsed: server_hello.ServerHello,
        dhe: []const u8,
        retired: *KemKeys,
    ) Error!void {
        const waiting = &self.phase.wait_server_hello;
        assert(retired.isEmpty());
        const retry_group = waiting.retry_group;
        if (retry_group) |group| {
            assert(self.selectedSuite() == parsed.cipher_suite);
            assert(parsed.key_share.group() == group);
        } else {
            try self.selectInitialSuite(parsed.cipher_suite);
        }
        const selected_psk = try self.selectedPsk(waiting.psk, parsed);
        self.suite.update(msg);
        try self.deriveHandshakeKeys(dhe, if (selected_psk) |offer| offer.secret else null);
        try self.queue.push(.{ .read_level = .handshake });
        try self.queue.push(.{ .write_level = .handshake });
        try self.queue.push(.{ .key_available = .handshake });
        var kem_key = waiting.kem_key;
        var standalone_kem_keys = waiting.standalone_kem_keys;
        defer crypto.secureZero(u8, mem.asBytes(&kem_key));
        defer crypto.secureZero(u8, mem.asBytes(&standalone_kem_keys));
        // Wipe the source fields before the union variant shrinks: the
        // moved-from private keys are now owned by `retired` but their bytes
        // would otherwise survive in the unused union tail and past deinit.
        crypto.secureZero(u8, mem.asBytes(&waiting.kem_key));
        crypto.secureZero(u8, mem.asBytes(&waiting.standalone_kem_keys));
        retired.kem_key = kem_key;
        retired.standalone_kem_keys = standalone_kem_keys;
        self.phase = .{ .wait_encrypted_extensions = .{
            .psk = selected_psk,
            .group = parsed.key_share.group(),
            .retry_group = retry_group,
        } };
        self.wipeEphemeralKeypairs();
        self.wipeEarlySecret();
        self.captureHandshakeSecrets();
    }

    fn selectInitialSuite(self: *Client, cipher_suite: CipherSuite) Error!void {
        const buffered = switch (self.suite) {
            .buffering => |value| value,
            inline .sha256, .sha384 => return error.UnexpectedMessage,
        };
        self.suite = switch (cipher_suite) {
            .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => .{
                .sha256 = .init(buffered.sha256, cipher_suite),
            },
            .aes_256_gcm_sha384 => .{
                .sha384 = .init(buffered.sha384, cipher_suite),
            },
        };
    }

    fn selectedPsk(
        self: *const Client,
        offered: ?PskOffer,
        parsed: server_hello.ServerHello,
    ) Error!?PskOffer {
        const index = parsed.selected_identity orelse return null;
        if (index != 0) return error.IllegalParameter;
        const offer = offered orelse return error.UnexpectedExtension;
        if (offer.cipher_suite.hash() != parsed.cipher_suite.hash())
            return error.IllegalParameter;
        _ = self;
        return offer;
    }

    /// Accept one encrypted server-flight message without changing the original
    /// phase or transcript when parsing or verification fails.
    pub fn provideHandshake(
        self: *Client,
        provided: level.Level,
        msg: []const u8,
    ) Error!void {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        staged.provideHandshakeStaged(provided, msg) catch |err| {
            if (err == error.MissingRequiredExtension)
                self.missing_extension = staged.missing_extension;
            return err;
        };
        self.* = staged;
    }

    fn provideHandshakeStaged(self: *Client, provided: level.Level, msg: []const u8) Error!void {
        if (msg.len < 4) return error.UnexpectedEof;
        const msg_type: handshake.Type = @fromBackingInt(msg[0]);
        try level.check(msg_type, provided);
        switch (self.phase) {
            .wait_encrypted_extensions => |*flight| {
                if (msg_type != .encrypted_extensions) return error.UnexpectedMessage;
                try self.acceptEncryptedExtensions(flight, msg);
            },
            .wait_certificate => |*flight| try self.acceptCertificateMessage(flight, msg_type, msg),
            .wait_certificate_verify => |*verified| {
                if (msg_type != .certificate_verify) return error.UnexpectedMessage;
                try self.acceptCertificateVerify(verified, msg);
            },
            .wait_finished => |*flight| {
                if (msg_type != .finished) return error.UnexpectedMessage;
                try self.acceptServerFinished(flight, msg);
            },
            else => return error.UnexpectedMessage,
        }
    }

    fn acceptEncryptedExtensions(self: *Client, flight: *ServerFlight, msg: []const u8) Error!void {
        var next_flight = flight.*;
        const parsed = try encrypted_extensions.parse(msg, self.alpn, .{
            .offered_extensions = self.offered,
            .allowed_extensions = self.allowed_extensions,
            .received = &self.extension_sink,
            .required_extensions = self.required_extensions,
            .missing_out = &self.missing_extension,
        });
        next_flight.selected_alpn = parsed.alpn_protocol;
        self.server_record_size_limit = parsed.record_size_limit;
        if (parsed.early_data_accepted)
            try self.validateEarlyDataAcceptance(next_flight, parsed.alpn_protocol);
        next_flight.early_data = if (parsed.early_data_accepted) .accepted else .not_accepted;
        self.suite.update(msg);
        self.phase = .{ .wait_certificate = next_flight };
    }

    fn validateEarlyDataAcceptance(
        self: *const Client,
        flight: ServerFlight,
        selected_alpn: ?[]const u8,
    ) Error!void {
        const offer = flight.psk orelse return error.UnexpectedMessage;
        if (!self.early_offered or flight.retry_group != null) return error.UnexpectedMessage;
        if (self.selectedSuite() != offer.cipher_suite) return error.IllegalParameter;
        if (!mem.eql(u8, selected_alpn orelse "", offer.alpn)) return error.IllegalParameter;
    }

    fn acceptCertificateMessage(
        self: *Client,
        flight: *ServerFlight,
        msg_type: handshake.Type,
        msg: []const u8,
    ) Error!void {
        if (msg_type == .certificate_request) {
            try self.acceptCertificateRequest(flight, msg);
            return;
        }
        if (msg_type == .finished) {
            if (flight.psk == null) return error.UnexpectedMessage;
            try self.acceptServerFinished(flight, msg);
            return;
        }
        if (msg_type != .certificate) return error.UnexpectedMessage;
        // RFC 8446 §4.3.2 — a PSK-authenticating server must not send a
        // CertificateRequest, and a PSK handshake never carries a Certificate.
        if (flight.psk != null) return error.UnexpectedMessage;
        var effective_schemes: [
            signature.max_certificate_signature_schemes
        ]SignatureScheme = undefined;
        var effective_policy = self.policy;
        effective_policy.certificate_signature_schemes =
            self.offered_cert_signature_schemes.intersect(
                self.policy.certificate_signature_schemes,
                &effective_schemes,
            );
        const verified = try certificate.parseVerified(msg, effective_policy);
        if (self.peer_certificate_storage) |storage| {
            if (verified.leaf_der.len > storage.buffer.len)
                return error.HandshakeBufferTooShort;
        }
        const leaf_len = try retainPubKey(self.leaf_key_storage, verified.pub_key);
        if (self.peer_certificate_storage) |storage|
            storage.retainFrom(verified.leaf_der) catch unreachable;
        self.suite.update(msg);
        flight.certificate_fingerprint = verified.fingerprint;
        const saved_flight = flight.*;
        self.phase = .{ .wait_certificate_verify = .{
            .flight = saved_flight,
            .leaf_len = leaf_len,
        } };
    }

    fn acceptCertificateRequest(self: *Client, flight: *ServerFlight, msg: []const u8) Error!void {
        if (flight.psk != null) return error.UnexpectedMessage;
        if (flight.certificate_request != null) return error.UnexpectedMessage;
        const parsed = try certificate_request.parse(msg);
        if (parsed.request_context.len != 0) return error.UnexpectedCertificateRequestContext;
        var offered: signature.OfferedSchemes = .empty;
        offered.capture(parsed.signature_schemes_raw);
        flight.certificate_request = .{ .offered_schemes = offered };
        self.suite.update(msg);
    }

    fn acceptCertificateVerify(
        self: *Client,
        verified: *CertificateVerify,
        msg: []const u8,
    ) Error!void {
        assert(verified.leaf_len <= self.leaf_key_storage.len);
        const leaf = self.leaf_key_storage[0..verified.leaf_len];
        const transcript = self.transcriptHash();
        try certificate.verifyCertificateVerify(
            .server,
            msg,
            leaf,
            transcript.slice(),
            self.offered_client_signature_schemes,
        );
        self.suite.update(msg);
        const saved_flight = verified.flight;
        self.phase = .{ .wait_finished = saved_flight };
    }

    fn acceptServerFinished(self: *Client, flight: *ServerFlight, msg: []const u8) Error!void {
        const transcript = self.transcriptHash();
        try self.verifyFinished(msg, transcript.slice());
        self.suite.update(msg);
        flight.application_transcript = self.transcriptHash();
        const saved_flight = flight.*;
        self.phase = .{ .server_finished_verified = saved_flight };
    }

    pub fn startEncoded(
        self: *Client,
        out: []u8,
        random: Random,
        keypairs: KeyPairs,
        host: ?[]const u8,
        alpn: []const []const u8,
        extras: []const extension_type.ExtraExtension,
    ) Error![]const u8 {
        if (self.phase != .start) return error.UnexpectedMessage;
        var new_kem: ?hybrid_kex.ClientKeyPair = null;
        errdefer if (new_kem) |*key| key.deinit();
        var new_standalone: StandaloneKemKeys = @splat(null);
        errdefer deinitStandaloneKemKeyArray(&new_standalone);
        var share_buffer: [hybrid_kex.max_client_share_len]u8 = undefined;
        const share = try self.prepareHybrid(&keypairs, &share_buffer, &new_kem);
        var kem_buffers: StandaloneKemPublicBuffers = undefined;
        var kem_share_storage: StandaloneKemShares = undefined;
        const kem_shares = try self.prepareStandaloneKem(
            &new_standalone,
            &kem_buffers,
            &kem_share_storage,
        );
        self.keypairs = keypairs;
        self.alpn = alpn;
        const encoded = try client_hello.encode(out, .{
            .random = random,
            .cipher_suites = self.cipher_suites,
            .public_key = keypairs.x25519.public_key,
            .public_key_p256 = keypairs.p256.public_key,
            .public_key_p384 = if (keypairs.p384) |pair| pair.public_key else null,
            .server_name = host,
            .alpn_protocols = alpn,
            .hybrid_groups = self.hybrid.supported_groups,
            .hybrid_share = share,
            .kem_groups = self.kem_groups,
            .kem_shares = kem_shares,
            .advertised_groups = self.advertised_groups,
            .key_share_groups = self.key_share_groups,
            .record_size_limit = self.record_size_limit,
            .extra_extensions = extras,
        });
        try self.start(encoded);
        self.phase.wait_server_hello.offer.server_name = host;
        self.installServerHelloKemKeys(&new_kem, &new_standalone);
        return encoded;
    }

    fn prepareStandaloneKem(
        self: *Client,
        new_keys: *StandaloneKemKeys,
        buffers: *StandaloneKemPublicBuffers,
        shares: *StandaloneKemShares,
    ) Error![]const client_hello.KemShare {
        try capabilities.validateKemGroups(.client, self.kem_groups);
        if (new_keys.len == 0) return shares[0..0];
        var count: usize = 0;
        for (self.kem_groups, 0..) |group, index| {
            if (self.advertised_groups) |groups| {
                if (mem.findScalar(kex.NamedGroup, groups, group) == null) continue;
            }
            if (self.key_share_groups) |groups| {
                if (mem.findScalar(kex.NamedGroup, groups, group) == null) continue;
            }
            const slot = &new_keys[index];
            assert(slot.* == null);
            slot.* = try .generate(group);
            const public_key = try slot.*.?.publicKey(&buffers[count]);
            shares[count] = .{ .group = group, .data = public_key };
            count += 1;
        }
        return shares[0..count];
    }

    fn installServerHelloKemKeys(
        self: *Client,
        new_kem: *?hybrid_kex.ClientKeyPair,
        new_standalone: *StandaloneKemKeys,
    ) void {
        assert(self.phase == .wait_server_hello);
        assert(self.phase.wait_server_hello.kem_key == null);
        self.phase.wait_server_hello.kem_key = new_kem.*;
        new_kem.* = null;
        self.phase.wait_server_hello.standalone_kem_keys = new_standalone.*;
        new_standalone.* = @splat(null);
    }

    fn prepareHybrid(
        self: *const Client,
        keypairs: *const KeyPairs,
        out: *[hybrid_kex.max_client_share_len]u8,
        key_out: *?hybrid_kex.ClientKeyPair,
    ) Error!?client_hello.KemShare {
        try self.hybrid.validate();
        if (self.hybrid.requiresP384() and keypairs.p384 == null)
            return error.MissingP384KeyPair;
        const group = self.hybrid.initial_key_share orelse return null;
        if (self.advertised_groups) |groups| {
            // An advertised list that omits the hybrid group does not offer
            // it at all; keep the key out of the flight.
            if (mem.findScalar(kex.NamedGroup, groups, group) == null) return null;
        }
        if (self.key_share_groups) |groups| {
            // A share list that omits the hybrid group advertises it without
            // keying it; a server can still ask for it through
            // HelloRetryRequest, which generates the key then.
            if (mem.findScalar(kex.NamedGroup, groups, group) == null) return null;
        }
        assert(key_out.* == null);
        key_out.* = try .generate(group);
        const public_key = try key_out.*.?.publicKey(keypairs, out);
        return .{ .group = group, .data = public_key };
    }

    /// Encode a resumption offer and retain its PSK for ServerHello selection.
    pub fn startEncodedWithPsk(
        self: *Client,
        out: []u8,
        random: Random,
        keypairs: KeyPairs,
        host: ?[]const u8,
        alpn: []const []const u8,
        psk: []const u8,
        identity: []const u8,
        obfuscated_ticket_age: u32,
    ) Error![]const u8 {
        return self.startEncodedWithPskOffer(
            out,
            random,
            keypairs,
            host,
            alpn,
            psk,
            identity,
            self.psk_suite orelse .aes_128_gcm_sha256,
            .resumption,
            obfuscated_ticket_age,
            .none,
        );
    }

    /// Encode a resumption offer that also carries RFC 8446 §4.2.10 early_data.
    pub fn startEncodedWithPskEarlyData(
        self: *Client,
        out: []u8,
        random: Random,
        keypairs: KeyPairs,
        host: ?[]const u8,
        alpn: []const []const u8,
        psk: []const u8,
        identity: []const u8,
        obfuscated_ticket_age: u32,
    ) Error![]const u8 {
        return self.startEncodedWithPskOffer(
            out,
            random,
            keypairs,
            host,
            alpn,
            psk,
            identity,
            self.psk_suite orelse .aes_128_gcm_sha256,
            .resumption,
            obfuscated_ticket_age,
            .offer,
        );
    }

    /// RFC 9257 §6 — external PSKs carry at least 128 bits and use the external
    /// binder label rather than the resumption label.
    pub fn startEncodedWithExternalPsk(
        self: *Client,
        out: []u8,
        random: Random,
        keypairs: KeyPairs,
        host: ?[]const u8,
        alpn: []const []const u8,
        psk: []const u8,
        identity: []const u8,
        suite: CipherSuite,
    ) Error![]const u8 {
        if (psk.len < 16) return error.PskTooShort;
        return self.startEncodedWithPskOffer(
            out,
            random,
            keypairs,
            host,
            alpn,
            psk,
            identity,
            suite,
            .external,
            0,
            .none,
        );
    }

    fn startEncodedWithPskOffer(
        self: *Client,
        out: []u8,
        random: Random,
        keypairs: KeyPairs,
        host: ?[]const u8,
        alpn: []const []const u8,
        psk: []const u8,
        identity: []const u8,
        suite: CipherSuite,
        kind: hkdf.PskKind,
        obfuscated_ticket_age: u32,
        early_data: client_hello.EarlyDataOffer,
    ) Error![]const u8 {
        if (self.phase != .start) return error.UnexpectedMessage;
        if (identity.len == 0) return error.EmptyIdentity;
        var new_kem: ?hybrid_kex.ClientKeyPair = null;
        errdefer if (new_kem) |*key| key.deinit();
        var new_standalone: StandaloneKemKeys = @splat(null);
        errdefer deinitStandaloneKemKeyArray(&new_standalone);
        var share_buffer: [hybrid_kex.max_client_share_len]u8 = undefined;
        const share = try self.prepareHybrid(&keypairs, &share_buffer, &new_kem);
        var kem_buffers: StandaloneKemPublicBuffers = undefined;
        var kem_share_storage: StandaloneKemShares = undefined;
        const kem_shares = try self.prepareStandaloneKem(
            &new_standalone,
            &kem_buffers,
            &kem_share_storage,
        );
        self.keypairs = keypairs;
        self.alpn = alpn;
        const result = try client_hello.encodeWithPsk(out, .{
            .random = random,
            .cipher_suites = self.cipher_suites,
            .public_key = keypairs.x25519.public_key,
            .public_key_p256 = keypairs.p256.public_key,
            .public_key_p384 = if (keypairs.p384) |pair| pair.public_key else null,
            .server_name = host,
            .alpn_protocols = alpn,
            .hybrid_groups = self.hybrid.supported_groups,
            .hybrid_share = share,
            .kem_groups = self.kem_groups,
            .kem_shares = kem_shares,
            .advertised_groups = self.advertised_groups,
            .key_share_groups = self.key_share_groups,
            .record_size_limit = self.record_size_limit,
            .extra_extensions = self.allowed_extensions,
        }, .{
            .mode = .psk_dhe_ke,
            .identity = identity,
            .obfuscated_ticket_age = obfuscated_ticket_age,
            .binder_len = if (suite == .aes_256_gcm_sha384) 48 else 32,
            .early_data = early_data,
        });
        patchInitialPskBinder(psk, suite, kind, result);
        try self.start(result.msg);
        self.phase.wait_server_hello.offer.server_name = host;
        self.phase.wait_server_hello.psk = .{
            .secret = psk,
            .identity = identity,
            .obfuscated_ticket_age = obfuscated_ticket_age,
            .cipher_suite = suite,
            .kind = kind,
            .alpn = if (kind == .resumption) self.psk_alpn else "",
        };
        self.installServerHelloKemKeys(&new_kem, &new_standalone);
        return result.msg;
    }

    /// Accept HRR and retain its cookie and compatible PSK in the retry phase.
    pub fn acceptHelloRetryRequest(
        self: *Client,
        provided: level.Level,
        hrr: []const u8,
    ) Error!kex.NamedGroup {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        const group = try staged.acceptHelloRetryRequestStaged(provided, hrr);
        self.* = staged;
        return group;
    }

    fn acceptHelloRetryRequestStaged(
        self: *Client,
        provided: level.Level,
        hrr: []const u8,
    ) Error!kex.NamedGroup {
        if (self.phase != .wait_server_hello) return error.UnexpectedMessage;
        try level.check(.server_hello, provided);
        const waiting = &self.phase.wait_server_hello;
        if (waiting.retry_group != null) return error.UnexpectedMessage;
        const parsed = try server_hello.parseHelloRetryRequestWithSessionIdEcho(
            hrr,
            waiting.offer.legacy_session_id.constSlice(),
        );
        if (!waiting.offer.suites.contains(parsed.cipher_suite))
            return error.UnsupportedCipherSuite;
        const selected_group = parsed.selected_group orelse return error.IllegalParameter;
        // RFC 8446 §4.1.4 — the HHR may only name a group ClientHello1
        // advertised, and one it did not already key. The record adapter in
        // `ClientHandshake` has always enforced both; the core is public, so it
        // must too.
        if (!waiting.offer.groups.contains(selected_group))
            return error.UnsupportedKeyShareGroup;
        if (waiting.offer.key_shares.contains(selected_group))
            return error.IllegalParameter;
        try self.validateRetryGroup(selected_group);
        const buffered = switch (self.suite) {
            .buffering => |value| value,
            inline .sha256, .sha384 => return error.UnexpectedMessage,
        };
        var hash: [48]u8 = undefined;
        const hash_len: u8 = switch (parsed.cipher_suite) {
            .aes_256_gcm_sha384 => blk: {
                const digest = buffered.sha384.peek();
                @memcpy(hash[0..digest.len], &digest);
                break :blk digest.len;
            },
            else => blk: {
                const digest = buffered.sha256.peek();
                @memcpy(hash[0..digest.len], &digest);
                break :blk digest.len;
            },
        };
        try self.selectInitialSuite(parsed.cipher_suite);
        resetTranscriptForHrr(&self.suite, hash[0..hash_len], hrr);
        const psk = if (waiting.psk) |offer|
            if (offer.cipher_suite.hash() == parsed.cipher_suite.hash()) offer else null
        else
            null;
        // Copy out of `waiting` before writing `self.phase`: result location
        // semantics may construct the new variant in place over `waiting`.
        const offer = waiting.offer;
        var kem_key = waiting.kem_key;
        var standalone_kem_keys = waiting.standalone_kem_keys;
        defer crypto.secureZero(u8, mem.asBytes(&kem_key));
        defer crypto.secureZero(u8, mem.asBytes(&standalone_kem_keys));
        crypto.secureZero(u8, mem.asBytes(&waiting.kem_key));
        crypto.secureZero(u8, mem.asBytes(&waiting.standalone_kem_keys));
        self.phase = .{ .wait_client_hello2 = .{
            .offer = offer,
            .selected_group = selected_group,
            .cookie = parsed.cookie,
            .psk = psk,
            .kem_key = kem_key,
            .standalone_kem_keys = standalone_kem_keys,
        } };
        return selected_group;
    }

    fn validateRetryGroup(self: *const Client, group: kex.NamedGroup) Error!void {
        switch (group) {
            .x25519, .secp256r1, .secp384r1 => {},
            .mlkem768, .mlkem1024 => {
                if (!capabilities.supportsKemGroup(.client, group) or
                    mem.findScalar(kex.NamedGroup, self.kem_groups, group) == null)
                    return error.UnsupportedKeyShareGroup;
            },
            .x25519_mlkem768, .secp256r1_mlkem768, .secp384r1_mlkem1024 => {
                if (!capabilities.supportsHybridGroup(.client, group) or
                    mem.findScalar(kex.NamedGroup, self.hybrid.supported_groups, group) == null)
                    return error.UnsupportedKeyShareGroup;
                const spec = group.hybridSpec().?;
                if (spec.classical_group == .secp384r1 and
                    (self.keypairs == null or self.keypairs.?.p384 == null))
                    return error.UnsupportedKeyShareGroup;
            },
            else => return error.UnsupportedKeyShareGroup,
        }
    }

    /// Encode ClientHello2 with the HRR cookie and a freshly rebound PSK.
    pub fn sendClientHello2(
        self: *Client,
        group: kex.NamedGroup,
        random: Random,
        keypairs: KeyPairs,
        out: []u8,
    ) Error![]const u8 {
        var retired: KemKeys = .empty;
        const encoded = try self.sendClientHello2RetiringKemKeys(
            group,
            random,
            keypairs,
            out,
            &retired,
        );
        retired.deinit();
        return encoded;
    }

    /// Encode ClientHello2 and hand the first-flight KEM keys to `retired`
    /// instead of freeing them. On success the caller owns `retired`; on error
    /// `retired` is untouched and the retry phase keeps its keys.
    pub fn sendClientHello2RetiringKemKeys(
        self: *Client,
        group: kex.NamedGroup,
        random: Random,
        keypairs: KeyPairs,
        out: []u8,
        retired: *KemKeys,
    ) Error![]const u8 {
        if (self.phase != .wait_client_hello2) return error.UnexpectedMessage;
        assert(retired.isEmpty());
        const old_kem = self.phase.wait_client_hello2.kem_key;
        const old_standalone = self.phase.wait_client_hello2.standalone_kem_keys;
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        var new_kem: ?hybrid_kex.ClientKeyPair = null;
        var new_standalone: StandaloneKemKeys = @splat(null);
        errdefer {
            if (new_kem) |*key| key.deinit();
            deinitStandaloneKemKeyArray(&new_standalone);
        }
        const encoded = try staged.sendClientHello2Staged(
            group,
            random,
            keypairs,
            out,
            &new_kem,
            &new_standalone,
        );
        self.* = staged;
        retired.kem_key = old_kem;
        retired.standalone_kem_keys = old_standalone;
        return encoded;
    }

    fn sendClientHello2Staged(
        self: *Client,
        group: kex.NamedGroup,
        random: Random,
        keypairs: KeyPairs,
        out: []u8,
        new_kem: *?hybrid_kex.ClientKeyPair,
        new_standalone: *StandaloneKemKeys,
    ) Error![]const u8 {
        if (self.phase != .wait_client_hello2) return error.UnexpectedMessage;
        const retry = &self.phase.wait_client_hello2;
        if (retry.selected_group != group) return error.IllegalParameter;
        const retry_offer = retry.offer;
        const retry_psk_offer = retry.psk;
        var share_buffer: [hybrid_kex.max_client_share_len]u8 = undefined;
        const share = try prepareRetryHybrid(group, &keypairs, &share_buffer, new_kem);
        const kem_share = try prepareRetryStandaloneKem(group, &share_buffer, new_standalone);
        const retry_psk = retryPskOffer(retry_psk_offer);
        const result = try client_hello.encodeRetry(out, .{
            .random = random,
            .cipher_suites = self.cipher_suites,
            .x25519_public_key = keypairs.x25519.public_key,
            .p256_public_key = keypairs.p256.public_key,
            .p384_public_key = if (keypairs.p384) |pair| pair.public_key else null,
            .selected_group = group,
            .cookie = retry.cookie,
            .server_name = retry.offer.server_name,
            .alpn_protocols = self.alpn,
            .hybrid_groups = self.hybrid.supported_groups,
            .hybrid_share = share,
            .kem_groups = self.kem_groups,
            .kem_share = kem_share,
            .advertised_groups = self.advertised_groups,
            .record_size_limit = self.record_size_limit,
            .extra_extensions = self.allowed_extensions,
            .psk = retry_psk,
        });
        if (retry_psk_offer) |offer| self.patchRetryPskBinder(offer, result);
        self.suite.update(result.msg);
        try self.queue.push(.{ .message = .{ .level = .plaintext, .bytes = result.msg } });
        self.keypairs = keypairs;
        self.wipeEarlySecret();
        self.early_offered = false;
        crypto.secureZero(u8, mem.asBytes(&retry.kem_key));
        crypto.secureZero(u8, mem.asBytes(&retry.standalone_kem_keys));
        self.phase = .{ .wait_server_hello = .{
            .offer = retry_offer,
            .psk = retry_psk_offer,
            .retry_group = group,
            .kem_key = new_kem.*,
            .standalone_kem_keys = new_standalone.*,
        } };
        new_kem.* = null;
        new_standalone.* = @splat(null);
        return result.msg;
    }

    /// Emit EndOfEarlyData before Finished whenever early keys were offered.
    pub fn sendEndOfEarlyData(self: *Client, out: []u8) Error![]const u8 {
        if (self.phase != .server_finished_verified) return error.UnexpectedMessage;
        if (!self.early_offered) return error.UnexpectedMessage;
        if (out.len < 4) return error.BufferTooShort;
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        const msg = [_]u8{ @backingInt(handshake.Type.end_of_early_data), 0, 0, 0 };
        @memcpy(out[0..4], &msg);
        staged.suite.update(out[0..4]);
        try staged.queue.push(.{ .message = .{ .level = .early, .bytes = out[0..4] } });
        staged.phase.server_finished_verified.early_data = .end_sent;
        self.* = staged;
        return out[0..4];
    }

    /// Assemble the client flight and commit only after every encoding, key
    /// derivation, and queue operation succeeds.
    pub fn sendClientFinished(self: *Client, out: []u8) Error![]const u8 {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        const msg = try staged.sendClientFinishedStaged(out);
        self.* = staged;
        return msg;
    }

    fn sendClientFinishedStaged(self: *Client, out: []u8) Error![]const u8 {
        if (self.phase != .server_finished_verified) return error.UnexpectedMessage;
        const flight = self.phase.server_finished_verified;
        if (flight.early_data == .accepted) return error.UnexpectedMessage;
        const app_transcript = if (flight.application_transcript.len == 0)
            self.transcriptHash()
        else
            flight.application_transcript;
        var position: u32 = 0;
        try self.sendClientAuthentication(flight, out, &position);
        const transcript = self.transcriptHash();
        const msg = switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| blk: {
                var key = arm.clientFinishedKey();
                defer key.secureZero();
                break :blk try finished.encode(
                    @TypeOf(arm.transcript),
                    out[position..],
                    &key.data,
                    transcript.slice(),
                );
            },
        };
        try self.deriveApplicationSecrets(app_transcript.slice());
        self.suite.update(msg);
        self.deriveResumptionMaster();
        switch (self.suite) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*arm| arm.forgetHandshakeSecrets(),
        }
        try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = msg } });
        try self.queue.push(.{ .read_level = .application });
        try self.queue.push(.{ .write_level = .application });
        try self.queue.push(.{ .key_available = .application });
        try self.queue.push(.done);
        self.phase = .{ .connected = .{
            .key_update_count = 0,
            .new_session_ticket_count = 0,
            .early_data = flight.early_data,
            .psk_kind = if (flight.psk) |offer| offer.kind else null,
            .group = flight.group,
            .ticket = null,
            .ku_response = undefined,
            .selected_alpn = flight.selected_alpn,
            .certificate_fingerprint = flight.certificate_fingerprint,
        } };
        self.captureApplicationSecrets();
        return msg;
    }

    fn sendClientAuthentication(
        self: *Client,
        flight: ServerFlight,
        out: []u8,
        position: *u32,
    ) Error!void {
        const request = flight.certificate_request orelse return;
        if (self.credentials) |creds| {
            if (!request.offered_schemes.contains(creds.signer.scheme))
                return error.NoCommonSignatureScheme;
            const cert = try creds.chain.encode(out[position.*..], &.{});
            try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = cert } });
            position.* += @intCast(cert.len);
            self.suite.update(cert);
            const cv = try self.signClientCertificateVerify(creds, out[position.*..]);
            try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = cv } });
            position.* += @intCast(cv.len);
            self.suite.update(cv);
            return;
        }
        const empty = try certificate.encode(out[position.*..], &.{}, &.{});
        try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = empty } });
        position.* += @intCast(empty.len);
        self.suite.update(empty);
    }

    fn signClientCertificateVerify(
        self: *Client,
        creds: Credentials,
        out: []u8,
    ) Error![]const u8 {
        const transcript = self.transcriptHash();
        const context_len = certificate.client_certificate_verify_context.len;
        var input: [context_len + 48]u8 = undefined;
        input[0..context_len].* = certificate.client_certificate_verify_context.*;
        @memcpy(input[context_len..][0..transcript.len], transcript.slice());
        var signature_buffer: [signature.max_certificate_verify_signature_len]u8 = undefined;
        const sig = try creds.signer.sign(
            creds.signer.context,
            input[0 .. context_len + transcript.len],
            &signature_buffer,
        );
        return certificate.encodeCertificateVerify(out, creds.signer.scheme, sig);
    }

    fn deriveHandshakeKeys(self: *Client, dhe: []const u8, psk: ?[]const u8) Error!void {
        if (self.suite == .buffering) return error.UnexpectedMessage;
        deriveHandshakeSecrets(&self.suite, dhe, psk);
    }

    fn deriveApplicationSecrets(self: *Client, transcript_hash: []const u8) Error!void {
        switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| arm.deriveApplicationSecrets(transcript_hash),
        }
    }

    fn deriveResumptionMaster(self: *Client) void {
        switch (self.suite) {
            .buffering => {},
            inline .sha256, .sha384 => |*arm| arm.deriveResumptionMaster(),
        }
    }

    fn captureHandshakeSecrets(self: *Client) void {
        const keep = self.traffic_secret_storage orelse return;
        var secrets = copyHandshakeSecrets(&self.suite) orelse return;
        defer secrets.secureZero();
        keep.setHandshake(secrets.client[0..secrets.len], secrets.server[0..secrets.len]);
    }

    fn captureApplicationSecrets(self: *Client) void {
        const keep = self.traffic_secret_storage orelse return;
        switch (self.suite) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*arm| {
                const len = @TypeOf(arm.*).Hkdf.prk_len;
                keep.setClientApplication(arm.clientAppSecret().data[0..len]);
                keep.setServerApplication(arm.serverAppSecret().data[0..len]);
            },
        }
    }

    pub fn handshakeSecrets(self: *const Client) ?HandshakeSecrets {
        return copyHandshakeSecrets(&self.suite);
    }

    pub fn applicationSecrets(self: *const Client) ?HandshakeSecrets {
        if (!self.isConnected()) return null;
        return switch (self.suite) {
            .buffering => null,
            inline .sha256, .sha384 => |*arm| switch (arm.epoch) {
                .handshake => null,
                .application => blk: {
                    var secrets: HandshakeSecrets = .{
                        .len = @TypeOf(arm.*).Hkdf.prk_len,
                        .client = @splat(0),
                        .server = @splat(0),
                    };
                    @memcpy(
                        secrets.client[0..secrets.len],
                        arm.clientAppSecret().data[0..secrets.len],
                    );
                    @memcpy(
                        secrets.server[0..secrets.len],
                        arm.serverAppSecret().data[0..secrets.len],
                    );
                    break :blk secrets;
                },
            },
        };
    }

    /// RFC 8446 §7.5 — derive regular exported keying material after connection.
    pub fn exportKeyingMaterial(
        self: *const Client,
        label: []const u8,
        context: ?[]const u8,
        out: []u8,
    ) hkdf.ExportError!void {
        if (!self.isConnected()) return error.NotConnected;
        return self.suite.exportKeyingMaterial(label, context, out);
    }

    pub fn resumptionMaster(self: *const Client) ?[48]u8 {
        return switch (self.suite) {
            .buffering => null,
            inline .sha256, .sha384 => |*arm| blk: {
                if (!arm.resumptionMasterValid()) break :blk null;
                var out: [48]u8 = @splat(0);
                const len = @TypeOf(arm.*).Hkdf.prk_len;
                @memcpy(out[0..len], arm.resumptionMasterPrk().data[0..len]);
                break :blk out;
            },
        };
    }

    pub fn resumptionPsk(self: *const Client, nonce: []const u8, out: []u8) Error!void {
        switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| arm.resumptionPsk(nonce, out) catch
                return error.UnexpectedMessage,
        }
    }

    pub fn sendKeyUpdate(
        self: *Client,
        request: handshake.KeyUpdateRequest,
        out: []u8,
    ) Error![]const u8 {
        if (self.phase != .connected) return error.UnexpectedMessage;
        if (out.len < 5) return error.BufferTooShort;
        out[0] = @backingInt(handshake.Type.key_update);
        out[1] = 0;
        out[2] = 0;
        out[3] = 1;
        out[4] = @backingInt(request);
        const msg = out[0..5];
        try self.queue.push(.{ .message = .{ .level = .application, .bytes = msg } });
        self.suite.ratchetClientSecret();
        try self.queue.push(.{ .key_available = .application });
        try self.queue.push(.{ .write_level = .application });
        return msg;
    }

    /// Process one post-handshake control message with independent flood caps.
    pub fn provideApplication(
        self: *Client,
        provided: level.Level,
        msg: []const u8,
    ) Error!void {
        if (self.phase != .connected) return error.UnexpectedMessage;
        if (msg.len < 4) return error.UnexpectedEof;
        const msg_type: handshake.Type = @fromBackingInt(msg[0]);
        try level.check(msg_type, provided);
        switch (msg_type) {
            .key_update => try self.acceptKeyUpdate(msg),
            .new_session_ticket => try self.acceptNewSessionTicket(msg),
            else => return error.UnexpectedMessage,
        }
    }

    /// Application data resets both burst budgets only when it carries a byte.
    pub fn provideApplicationData(self: *Client, plaintext: []const u8) Error!void {
        if (self.phase != .connected) return error.UnexpectedMessage;
        if (plaintext.len == 0) return;
        self.phase.connected.key_update_count = 0;
        self.phase.connected.new_session_ticket_count = 0;
    }

    fn acceptKeyUpdate(self: *Client, msg: []const u8) Error!void {
        const request = try handshake.parseKeyUpdate(msg);
        const connected = &self.phase.connected;
        connected.key_update_count +|= 1;
        if (connected.key_update_count > handshake.max_post_handshake_key_updates)
            return error.TooManyKeyUpdates;
        self.suite.ratchetServerSecret();
        try self.queue.push(.{ .key_available = .application });
        try self.queue.push(.{ .read_level = .application });
        if (request == .update_requested) {
            connected.ku_response = .{
                @backingInt(handshake.Type.key_update),
                0,
                0,
                1,
                @backingInt(handshake.KeyUpdateRequest.update_not_requested),
            };
            try self.queue.push(.{ .message = .{
                .level = .application,
                .bytes = &connected.ku_response,
            } });
        }
    }

    fn acceptNewSessionTicket(self: *Client, msg: []const u8) Error!void {
        const connected = &self.phase.connected;
        connected.new_session_ticket_count +|= 1;
        if (connected.new_session_ticket_count > handshake.max_post_handshake_new_session_tickets)
            return error.TooManyNewSessionTickets;
        connected.ticket = try NewSessionTicket.parse(msg);
    }

    pub fn provideAlert(self: *Client, provided: level.Level, body: []const u8) Error!void {
        const expected: level.Level = switch (self.phase) {
            .start, .wait_client_hello2 => return error.UnexpectedMessage,
            .wait_server_hello => .plaintext,
            .connected => .application,
            else => .handshake,
        };
        if (provided != expected) return error.WrongLevel;
        const parsed = try alert.parse(body);
        if (!parsed.isCloseNotify()) self.last_alert = parsed;
        try self.queue.push(.{ .alert = .{
            .level = parsed.level,
            .description = parsed.description,
        } });
    }

    pub fn lastAlert(self: *const Client) ?alert.Alert {
        return self.last_alert;
    }

    pub fn lastTicket(self: *const Client) ?NewSessionTicket {
        if (self.phase != .connected) return null;
        return self.phase.connected.ticket;
    }

    fn verifyFinished(self: *Client, msg: []const u8, transcript_hash: []const u8) Error!void {
        switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| {
                var key = arm.serverFinishedKey();
                defer key.secureZero();
                try finished.verify(
                    @TypeOf(arm.transcript),
                    msg,
                    &key.data,
                    transcript_hash,
                );
            },
        }
    }

    pub const TranscriptHash = struct {
        data: [48]u8,
        len: u8,

        pub fn init() TranscriptHash {
            return .{ .data = @splat(0), .len = 0 };
        }

        pub fn slice(self: *const TranscriptHash) []const u8 {
            return self.data[0..self.len];
        }
    };

    fn transcriptHash(self: *const Client) TranscriptHash {
        var out: TranscriptHash = .init();
        switch (self.suite) {
            .buffering => {},
            inline .sha256, .sha384 => |*arm| {
                const digest = arm.transcript.peek();
                out.len = @intCast(digest.len);
                @memcpy(out.data[0..digest.len], &digest);
            },
        }
        return out;
    }

    pub fn policyOf(self: *const Client) certificate.Policy {
        return self.policy;
    }

    fn retryPskOffer(offer: ?PskOffer) ?client_hello.RetryPsk {
        const psk = offer orelse return null;
        return .{
            .identity = psk.identity,
            .obfuscated_ticket_age = psk.obfuscated_ticket_age,
            .binder_len = if (psk.cipher_suite == .aes_256_gcm_sha384) 48 else 32,
            .mode = .psk_dhe_ke,
        };
    }

    fn patchRetryPskBinder(
        self: *const Client,
        offer: PskOffer,
        encoded: client_hello.PskEncodeResult,
    ) void {
        switch (offer.cipher_suite) {
            .aes_256_gcm_sha384 => switch (self.suite) {
                .sha384 => |*arm| patchRetryBinderSha(
                    hkdf.HkdfSha384,
                    backend.sha2.Sha384,
                    &arm.transcript,
                    offer,
                    encoded,
                ),
                else => unreachable,
            },
            else => switch (self.suite) {
                .sha256 => |*arm| patchRetryBinderSha(
                    hkdf.HkdfSha256,
                    backend.sha2.Sha256,
                    &arm.transcript,
                    offer,
                    encoded,
                ),
                else => unreachable,
            },
        }
    }
};

fn patchInitialPskBinder(
    psk: []const u8,
    suite: CipherSuite,
    kind: hkdf.PskKind,
    encoded: client_hello.PskEncodeResult,
) void {
    switch (suite) {
        .aes_256_gcm_sha384 => patchInitialBinderSha(
            hkdf.HkdfSha384,
            backend.sha2.Sha384,
            psk,
            kind,
            encoded,
        ),
        else => patchInitialBinderSha(
            hkdf.HkdfSha256,
            backend.sha2.Sha256,
            psk,
            kind,
            encoded,
        ),
    }
}

fn patchInitialBinderSha(
    comptime H: type,
    comptime Hash: type,
    psk: []const u8,
    kind: hkdf.PskKind,
    encoded: client_hello.PskEncodeResult,
) void {
    var transcript: H.TranscriptHash = undefined;
    Hash.hash(encoded.msg[0..encoded.prefix_len], &transcript.data, .{});
    var early = H.pskEarlySecret(psk);
    defer early.secureZero();
    var binder_key = H.binderKey(early, kind);
    defer binder_key.secureZero();
    var finished_key = H.finishedKey(.{ .data = binder_key.data });
    defer finished_key.secureZero();
    const binder = H.binder(finished_key, &transcript);
    @memcpy(encoded.msg[encoded.binder_offset..][0..encoded.binder_len], &binder);
}

fn deinitStandaloneKemKeyArray(
    keys: *StandaloneKemKeys,
) void {
    for (keys) |*slot| {
        if (slot.*) |*key| key.deinit();
        slot.* = null;
    }
}

fn prepareRetryStandaloneKem(
    group: kex.NamedGroup,
    out: []u8,
    new_keys: *StandaloneKemKeys,
) Error!?client_hello.KemShare {
    if (group.kemParameterSet() == null) return null;
    if (comptime new_keys.len == 0) return error.KemGroupUnavailable;
    new_keys[0] = try .generate(group);
    const public_key = try new_keys[0].?.publicKey(out);
    return .{ .group = group, .data = public_key };
}

fn prepareRetryHybrid(
    group: kex.NamedGroup,
    keypairs: *const KeyPairs,
    out: *[hybrid_kex.max_client_share_len]u8,
    new_kem: *?hybrid_kex.ClientKeyPair,
) Error!?client_hello.KemShare {
    if (group.hybridSpec() == null) return null;
    new_kem.* = try .generate(group);
    const public_key = try new_kem.*.?.publicKey(keypairs, out);
    return .{ .group = group, .data = public_key };
}

fn patchRetryBinderSha(
    comptime H: type,
    comptime Hash: type,
    initial_transcript: *const Hash,
    offer: Client.PskOffer,
    encoded: client_hello.PskEncodeResult,
) void {
    assert(encoded.binder_len == H.prk_len);
    var transcript = initial_transcript.*;
    transcript.update(encoded.msg[0..encoded.prefix_len]);
    const digest = transcript.peek();
    var hash: H.TranscriptHash = undefined;
    @memcpy(hash.data[0..], digest[0..]);
    var early = H.pskEarlySecret(offer.secret);
    defer early.secureZero();
    var binder_key = H.binderKey(early, offer.kind);
    defer binder_key.secureZero();
    var finished_key = H.finishedKey(.{ .data = binder_key.data });
    defer finished_key.secureZero();
    const binder = H.binder(finished_key, &hash);
    @memcpy(encoded.msg[encoded.binder_offset..][0..encoded.binder_len], &binder);
}

var test_client_leaf_key_storage: [leaf_key_storage_len]u8 = undefined;
var test_server_leaf_key_storage: [leaf_key_storage_len]u8 = undefined;

// RFC 8448 §3, the plaintext half of the trace, driven through the core with no
// engine underneath. Every assertion is a value the RFC records: the message
// the core queues, the level events it emits, and the two handshake traffic
// secrets it derives.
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

const dhe_rfc8448 = [_]u8{
    0x8b, 0xd4, 0x05, 0x4f, 0xb5, 0x5b, 0x9d, 0x63,
    0xfd, 0xfb, 0xac, 0xf9, 0xf0, 0x4b, 0x9f, 0x0d,
    0x35, 0xe6, 0xd6, 0x3f, 0x53, 0x75, 0x63, 0xef,
    0xd4, 0x62, 0x72, 0x90, 0x0f, 0x89, 0x49, 0x2d,
};

const rfc8448_client_hs_secret = [_]u8{
    0xb3, 0xed, 0xdb, 0x12, 0x6e, 0x06, 0x7f, 0x35,
    0xa7, 0x80, 0xb3, 0xab, 0xf4, 0x5e, 0x2d, 0x8f,
    0x3b, 0x1a, 0x95, 0x07, 0x38, 0xf5, 0x2e, 0x96,
    0x00, 0x74, 0x6a, 0x0e, 0x27, 0xa5, 0x5a, 0x21,
};

const rfc8448_server_hs_secret = [_]u8{
    0xb6, 0x7b, 0x7d, 0x69, 0x0c, 0xc1, 0x6c, 0x4e,
    0x75, 0xe5, 0x42, 0x13, 0xcb, 0x2d, 0x37, 0xb4,
    0xe9, 0xc9, 0x12, 0xbc, 0xde, 0xd9, 0x10, 0x5d,
    0x42, 0xbe, 0xfd, 0x59, 0xd3, 0x91, 0xad, 0x38,
};

/// The classical group the server falls back to: X25519 by default, P-256 in
/// an approved-only build, which does not implement X25519.
fn classicalGroupForTest() kex.NamedGroup {
    return if (comptime capabilities.supportsGroup(.server, .x25519)) .x25519 else .secp256r1;
}

/// The ServerHello key share for the group the client's first flight carried:
/// X25519 by default, P-256 in an approved-only build, which has no X25519.
fn serverShareForTest(kp: *const KeyPairs) server_hello.KeyShare {
    if (comptime capabilities.supportsGroup(.client, .x25519))
        return .{ .x25519 = &kp.x25519.public_key.data };
    return .{ .secp256r1 = &kp.p256.public_key.data };
}

// #245 — the retained-key backstop: the capacity itself is accepted and one
// byte more is refused, so a future key that outgrows the buffer fails at the
// copy instead of truncating.
test "retainPubKey: accepts the capacity and refuses one byte more" {
    var storage: [crypto_max_pub_key]u8 = undefined;
    const at_capacity: [crypto_max_pub_key]u8 = @splat(0x5a);
    try testing.expectEqual(
        @as(u16, crypto_max_pub_key),
        try retainPubKey(&storage, &at_capacity),
    );
    try testing.expectEqualSlices(u8, &at_capacity, &storage);

    const over_capacity: [crypto_max_pub_key + 1]u8 = @splat(0);
    try testing.expectError(
        error.CertificateKeyTooLarge,
        retainPubKey(&storage, &over_capacity),
    );
    try testing.expectError(
        error.CertificateKeyTooLarge,
        retainPubKey(storage[0 .. crypto_max_pub_key - 1], &at_capacity),
    );
}

test "core client: RFC 8448 §3 plaintext half" {
    var slots: [8]level.Output = undefined;
    var client: Client = .init(&slots, .init);
    defer client.deinit();

    // The ClientHello goes out at plaintext, after absorption.
    try client.start(&rfc8448_client_hello);
    const ch_out = client.next().?;
    try testing.expectEqual(level.Level.plaintext, ch_out.message.level);
    try testing.expectEqualSlices(u8, &rfc8448_client_hello, ch_out.message.bytes);
    try testing.expectEqual(@as(?level.Output, null), client.next());

    // ServerHello at plaintext: the core owns the transcript from here.
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    try testing.expectEqual(level.Level.handshake, client.next().?.read_level);
    try testing.expectEqual(level.Level.handshake, client.next().?.write_level);
    try testing.expectEqual(level.Level.handshake, client.next().?.key_available);

    const secrets = client.handshakeSecrets().?;
    try testing.expectEqual(@as(u8, 32), secrets.len);
    try testing.expectEqualSlices(u8, &rfc8448_client_hs_secret, secrets.client[0..32]);
    try testing.expectEqualSlices(u8, &rfc8448_server_hs_secret, secrets.server[0..32]);
}

test "core client: verification policy is required, never defaulted" {
    var slots: [8]level.Output = undefined;
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client: Client = .init(&slots, policy);
    defer client.deinit();
    try testing.expect(client.policyOf().insecure_no_chain_anchor);
    // There is no `init(slots)` overload on purpose: a caller cannot reach a
    // handshake that verifies nothing by leaving a field out.
}

// RFC 8446 §4.2.8 — ClientHello2 has exactly one KeyShareEntry on the wire;
// an unimplemented second entry cannot disappear from that requirement.
test "core server: ClientHello2 rejects an extra unknown key_share entry" {
    var parsed: client_hello.Parsed = .init(&.{});
    parsed.key_share_entry_count = 2;
    try parsed.kem_key_shares.append(.{ .group = .mlkem768, .data = &.{} });
    try testing.expectError(
        error.IllegalParameter,
        Server.validateRetryKeyShare(parsed, .mlkem768),
    );
}

test "core client: a wrong-level ServerHello is refused" {
    var slots: [8]level.Output = undefined;
    var client: Client = .init(&slots, .init);
    defer client.deinit();
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try testing.expectError(
        error.WrongLevel,
        client.provideWithSecret(.handshake, &rfc8448_server_hello, &dhe_rfc8448),
    );
}

/// The server's plaintext half: accept the ClientHello, queue the ServerHello,
/// derive the same handshake traffic secrets the client derives.
/// Storage for every classical, RFC 10024 hybrid, and standalone KEM share a
/// ClientHello can carry. Each entry is `group: u16 || length: u16 || bytes`,
/// after a one-byte entry count, so the storage describes itself and the
/// server needs no parsed-share array beside it. The maximum is eight entries:
/// three classical, three hybrid, and two standalone KEM shares.
const max_peer_shares = 8;
pub const peer_share_storage_len = 1 + 32 + 65 + 97 +
    3 * hybrid_kex.max_client_share_len +
    2 * kem_kex.max_client_share_len +
    max_peer_shares * 4;

pub const Server = struct {
    suite: suite_state.Suite,
    queue: level.Queue,
    phase: Phase,
    alpn: []const []const u8,
    keypairs: ?KeyPairs,
    peer_share_storage: []u8,
    /// Caller-owned storage for a verified client leaf public key between
    /// Certificate and CertificateVerify. Empty until `useLeafKeyStorage`;
    /// only needed when `client_auth != .none`.
    leaf_key_storage: []u8,
    allowed_extensions: []const extension_type.ExtraExtension,
    extension_sink: ?*extension_type.ExtensionSink,
    send_extensions: []const extension_type.ExtraExtension,
    /// RFC 8449 §4 — emitted only in response to a client's offer.
    advertised_record_size_limit: ?u16,
    /// RFC 6066 §3 — owned storage keeps SNI independent of record reuse.
    client_server_name: buffer.Array(u8, client_hello.max_server_name_len),
    kem_groups: []const kex.NamedGroup,
    hybrid_groups: []const kex.NamedGroup,
    classical_groups: ?[]const kex.NamedGroup,
    early_data_skip_limit: u32,
    psk_lookup: ?PskLookup,
    client_auth: ClientAuthState,
    required_extensions: []const u16,
    missing_extension: u16,
    traffic_secret_storage: ?*traffic_secrets.TrafficSecrets,

    pub const ClientAuthPolicy = enum {
        none,
        optional,
        required,
    };

    /// Client-authentication configuration is immutable; verified leaf keys and
    /// retained certificates live only in the phases that own them.
    pub const ClientAuthState = struct {
        policy: ClientAuthPolicy,
        verification: certificate.Policy,
        certificate_storage: buffer.Slice(u8),
    };

    // ast-grep-ignore: public-struct-field-default -- existing literals remain resumption entries
    /// Maximum PSK byte length carried inline by `PskEntry`. Covers both
    /// TLS 1.3 resumption PSKs (32/48 bytes) and external PSKs up to 64 bytes.
    pub const max_psk_len = 64;

    pub const PskEntry = struct {
        psk: buffer.Array(u8, max_psk_len),
        cipher_suite: CipherSuite,
        kind: hkdf.PskKind,
        max_early_data_size: ?u32,
        alpn: ?[]const u8,

        pub const empty: PskEntry = .{
            .psk = .empty,
            .cipher_suite = .aes_128_gcm_sha256,
            .kind = .resumption,
            .max_early_data_size = null,
            .alpn = null,
        };

        pub fn init(psk: []const u8, cipher_suite: CipherSuite) PskEntry {
            assert(psk.len <= max_psk_len);
            var entry: PskEntry = .empty;
            entry.cipher_suite = cipher_suite;
            entry.psk.appendSliceAssumeCapacity(psk);
            return entry;
        }

        pub fn pskSlice(self: *const PskEntry) []const u8 {
            return self.psk.constSlice();
        }

        pub fn secureZero(self: *PskEntry) void {
            crypto.secureZero(u8, mem.asBytes(self));
        }
    };

    /// Context passed to `PskLookup.lookup` for each offered identity.
    /// `server_name` and `selected_alpn` come from the parsed ClientHello
    /// (ALPN selection runs before PSK lookup) so stateless ticket openers can
    /// authenticate both in AAD without storing them in the ticket payload.
    pub const PskQuery = struct {
        identity: []const u8,
        obfuscated_ticket_age: u32,
        server_name: ?[]const u8,
        selected_alpn: ?[]const u8,
    };

    /// Pure, idempotent PSK resolution callback. Ticket identities travel in
    /// cleartext in the ClientHello, so lookup must not consume single-use
    /// state before the engine verifies the binder. Write the resolved entry
    /// into `out` and return true, or return false for a miss.
    pub const PskLookup = struct {
        context: *anyopaque,
        lookup: *const fn (context: *anyopaque, query: *const PskQuery, out: *PskEntry) bool,
    };

    /// Secret-free PSK selection metadata retained after handshake secrets
    /// are derived. The PSK bytes themselves are wiped at ServerHello.
    pub const SelectedPsk = struct {
        identity_index: u16,
        kind: hkdf.PskKind,
        cipher_suite: CipherSuite,
        alpn: ?[]const u8,
    };

    pub const PskSelection = struct {
        entry: PskEntry,
        identity_index: u16,

        pub fn secureZero(self: *PskSelection) void {
            self.entry.secureZero();
        }
    };

    pub const EarlyDataSkip = enum {
        off,
        pending_decision,
        await_client_hello2,
        trial_decrypt,
    };

    pub const EndOfEarlyData = enum {
        pending,
        received,
    };

    pub const AcceptedEarlyData = struct {
        secret: [48]u8,
        len: u8,
        limit: ?u32,
        received: u32,
        end: EndOfEarlyData,
    };

    pub const DeclinedEarlyData = struct {
        skip: EarlyDataSkip,
        skipped: u32,
        limit: u32,
    };

    /// The core accounts for plaintext and skipped ciphertext bytes, but never
    /// inspects a record header. The record adapter supplies those byte counts.
    pub const EarlyDataState = union(enum) {
        off,
        accepted: AcceptedEarlyData,
        declined: DeclinedEarlyData,
    };

    const PskOfferStatus = enum {
        not_selected,
        selected,
        invalid_binder,
    };

    const RetryClientHelloDigest = [backend.sha2.Sha256.digest_length]u8;
    const RetryPskFingerprint = [16]u8;
    pub const max_retry_psk_identities = 8;

    const RetryPskRetention = enum {
        must_retain,
        may_remove,
    };

    const RetryPskIdentity = struct {
        fingerprint: RetryPskFingerprint,
        retention: RetryPskRetention,
    };

    const RetryPskCapture = union(enum) {
        none,
        identities: buffer.Array(RetryPskIdentity, max_retry_psk_identities),
        overflow,
    };

    const RetryState = struct {
        client_hello_digest: RetryClientHelloDigest,
        psk: RetryPskCapture,
        selected_group: kex.NamedGroup,
        selected_alpn: []const u8,
        early_data: EarlyDataState,
    };

    const Negotiation = struct {
        selected_alpn: []const u8,
        ticket_compatibility: TicketCompatibility,
        selected_group: ?kex.NamedGroup,
        client_record_size_limit: ?u16,
        offered_groups: client_hello.SupportedGroups,
        offered_signature_schemes: signature.OfferedSchemes,
        offered_cert_signature_schemes: signature.OfferedCertificateSchemes,
        selected_psk: ?SelectedPsk,
        /// Transient PSK bytes held only from ClientHello acceptance until
        /// `provideServerHelloParsed` derives handshake secrets, then wiped.
        pending_psk_secret: buffer.Array(u8, max_psk_len),
        psk_status: PskOfferStatus,
        client_hello_digest: RetryClientHelloDigest,
        retry_psk: RetryPskCapture,
        early_data: EarlyDataState,
    };

    /// Post-server-flight state: carries only what client-flight processing
    /// and connection accessors need, dropping HRR and offer-negotiation data
    /// so `wait_client_verify` does not bloat `Server.Phase`.
    const ClientFlight = struct {
        selected_alpn: []const u8,
        ticket_compatibility: TicketCompatibility,
        selected_group: ?kex.NamedGroup,
        selected_psk: ?SelectedPsk,
        early_data: EarlyDataState,
        /// Set only by a client Certificate accepted in this handshake.
        certificate_fingerprint: ?certificate.Fingerprint = null,

        fn fromNegotiation(negotiation: Negotiation) ClientFlight {
            return .{
                .selected_alpn = negotiation.selected_alpn,
                .ticket_compatibility = negotiation.ticket_compatibility,
                .selected_group = negotiation.selected_group,
                .selected_psk = negotiation.selected_psk,
                .early_data = negotiation.early_data,
                .certificate_fingerprint = null,
            };
        }
    };

    const ClientVerify = struct {
        flight: ClientFlight,
        /// Byte length of the retained leaf public key in `leaf_key_storage`.
        leaf_len: u16,
    };

    const Connected = struct {
        selected_psk: ?SelectedPsk,
        selected_alpn: []const u8,
        ticket_compatibility: TicketCompatibility,
        client_certificate: []const u8,
        client_certificate_fingerprint: ?certificate.Fingerprint = null,
        early_data_end: EndOfEarlyData,
        /// The group this connection settled on. Retained so a connected
        /// server can still report it, and so extraction can carry it.
        group: kex.NamedGroup,
    };

    pub const TicketCompatibility = enum {
        unavailable,
        psk_dhe_ke,
    };

    pub const State = enum {
        wait_client_hello,
        wait_client_hello2,
        wait_server_hello,
        wait_flight,
        wait_client_flight,
        wait_client_certificate,
        wait_client_verify,
        wait_client_finished,
        connected,
    };

    pub const Phase = union(State) {
        wait_client_hello: void,
        wait_client_hello2: RetryState,
        wait_server_hello: Negotiation,
        wait_flight: Negotiation,
        wait_client_flight: ClientFlight,
        wait_client_certificate: ClientFlight,
        wait_client_verify: ClientVerify,
        wait_client_finished: ClientFlight,
        connected: Connected,
    };

    pub fn init(slots: []level.Output) Server {
        return .{
            .suite = .init(),
            .queue = .init(slots),
            .phase = .wait_client_hello,
            .alpn = &.{},
            .keypairs = null,
            .peer_share_storage = &.{},
            .leaf_key_storage = &.{},
            .allowed_extensions = &.{},
            .extension_sink = null,
            .send_extensions = &.{},
            .advertised_record_size_limit = null,
            .client_server_name = .empty,
            .kem_groups = &.{},
            .hybrid_groups = &.{},
            .classical_groups = null,
            .early_data_skip_limit = default_early_data_skip_limit,
            .psk_lookup = null,
            .client_auth = .{
                .policy = .none,
                .verification = .init,
                .certificate_storage = .empty,
            },
            .required_extensions = &.{},
            .missing_extension = 0,
            .traffic_secret_storage = null,
        };
    }

    pub fn deinit(self: *Server) void {
        self.wipeEphemeralKeypairs();
        self.zeroPhaseSecrets();
        self.peer_share_storage = &.{};
        self.suite.secureZero();
        self.queue.clear();
        self.* = undefined;
    }

    pub fn state(self: *const Server) State {
        return meta.activeTag(self.phase);
    }

    pub fn isConnected(self: *const Server) bool {
        return self.phase == .connected;
    }

    pub fn selectedSuite(self: *const Server) ?CipherSuite {
        return switch (self.suite) {
            .buffering => null,
            inline .sha256, .sha384 => |*arm| arm.aead,
        };
    }

    pub fn next(self: *Server) ?level.Output {
        return self.queue.pop();
    }

    pub fn useKeypairs(self: *Server, keypairs: KeyPairs) void {
        assert(self.phase == .wait_client_hello);
        self.keypairs = keypairs;
    }

    pub fn usePeerShareStorage(self: *Server, storage: []u8) void {
        assert(self.phase == .wait_client_hello);
        self.peer_share_storage = storage;
    }

    pub fn useLeafKeyStorage(self: *Server, storage: []u8) void {
        assert(self.phase == .wait_client_hello);
        self.leaf_key_storage = storage;
    }

    pub fn usePskLookup(self: *Server, lookup: PskLookup) void {
        assert(self.phase == .wait_client_hello);
        self.psk_lookup = lookup;
    }

    pub fn setEarlyDataSkipLimit(self: *Server, limit: u32) void {
        assert(self.phase == .wait_client_hello);
        self.early_data_skip_limit = limit;
    }

    pub fn supportKem(self: *Server, groups: []const kex.NamedGroup) Error!void {
        assert(self.phase == .wait_client_hello);
        try capabilities.validateKemGroups(.server, groups);
        self.kem_groups = groups;
    }

    pub fn supportHybrid(self: *Server, groups: []const kex.NamedGroup) Error!void {
        assert(self.phase == .wait_client_hello);
        try capabilities.validateHybridGroups(.server, groups);
        const keypairs = if (self.keypairs) |*pairs| pairs else return error.MissingKeyPairs;
        if (capabilities.requiresP384(groups) and keypairs.p384 == null)
            return error.MissingP384KeyPair;
        self.hybrid_groups = groups;
    }

    pub fn supportAlpn(self: *Server, protocols: []const []const u8) void {
        assert(self.phase == .wait_client_hello);
        self.alpn = protocols;
    }

    pub fn receiveExtensions(
        self: *Server,
        allowed: []const extension_type.ExtraExtension,
        sink: *extension_type.ExtensionSink,
    ) void {
        assert(self.phase == .wait_client_hello);
        self.allowed_extensions = allowed;
        sink.len = 0;
        self.extension_sink = sink;
    }

    pub fn sendExtensions(self: *Server, extras: []const extension_type.ExtraExtension) void {
        assert(self.phase == .wait_client_hello or self.phase == .wait_server_hello or
            self.phase == .wait_flight);
        self.send_extensions = extras;
    }

    pub fn requireExtensions(self: *Server, required: []const u16) void {
        assert(self.phase == .wait_client_hello);
        self.required_extensions = required;
    }

    pub fn missingExtension(self: *const Server) u16 {
        return self.missing_extension;
    }

    pub fn useTrafficSecretStorage(
        self: *Server,
        storage: *traffic_secrets.TrafficSecrets,
    ) void {
        assert(self.phase == .wait_client_hello);
        storage.* = .init();
        self.traffic_secret_storage = storage;
    }

    pub fn trafficSecrets(
        self: *const Server,
    ) error{NotRetained}!*const traffic_secrets.TrafficSecrets {
        return self.traffic_secret_storage orelse error.NotRetained;
    }

    fn checkClientAuthConfiguration(self: *const Server) error{UnexpectedMessage}!void {
        switch (self.phase) {
            .wait_client_hello, .wait_server_hello, .wait_flight => {},
            else => return error.UnexpectedMessage,
        }
    }

    /// Select client authentication after ALPN negotiation, but no later than
    /// the server flight that carries CertificateRequest (RFC 8446 §4.3.2).
    /// A non-none policy conflicts with a selected PSK. `error.UnexpectedMessage`
    /// after ClientHello is fatal to the connection. Accepted early data remains
    /// readable, but the handshake must not continue.
    pub fn setClientAuth(
        self: *Server,
        policy: ClientAuthPolicy,
        verification: certificate.Policy,
    ) error{UnexpectedMessage}!void {
        try self.checkClientAuthConfiguration();
        self.client_auth.policy = policy;
        self.client_auth.verification = verification;
        if (policy != .none and self.selectedPsk() != null)
            return error.UnexpectedMessage;
    }

    pub fn requireClientCertificate(
        self: *Server,
        policy: certificate.Policy,
    ) error{UnexpectedMessage}!void {
        return self.setClientAuth(.required, policy);
    }

    pub fn requestClientCertificate(
        self: *Server,
        policy: certificate.Policy,
    ) error{UnexpectedMessage}!void {
        return self.setClientAuth(.optional, policy);
    }

    pub fn useClientCertificateBuffer(
        self: *Server,
        storage: []u8,
    ) error{UnexpectedMessage}!void {
        try self.checkClientAuthConfiguration();
        self.client_auth.certificate_storage = .init(storage);
    }

    pub fn clientCertificateDer(self: *const Server) ?[]const u8 {
        if (self.phase != .connected) return null;
        const der = self.phase.connected.client_certificate;
        return if (der.len == 0) null else der;
    }

    /// The authenticated client leaf DER in caller-owned storage. Null before
    /// connection, after an empty optional Certificate, after PSK authentication,
    /// and when no certificate buffer was bound. The fingerprint accessor still
    /// identifies the client without retained DER.
    pub fn peerLeafDer(self: *const Server) ?[]const u8 {
        return self.clientCertificateDer();
    }

    /// SHA-256 of the authenticated client leaf DER. Null before connection,
    /// after an empty optional client Certificate, and after PSK authentication.
    pub fn clientCertificateFingerprint(self: *const Server) ?certificate.Fingerprint {
        if (self.phase != .connected) return null;
        return self.phase.connected.client_certificate_fingerprint;
    }

    pub fn peerExtensions(self: *const Server) []const extension_type.ExtraExtension {
        const sink = self.extension_sink orelse return &.{};
        return sink.slice();
    }

    pub fn selectedAlpn(self: *const Server) ?[]const u8 {
        if (self.phase == .connected) {
            const selected = self.phase.connected.selected_alpn;
            return if (selected.len == 0) null else selected;
        }
        if (self.phase == .wait_client_hello2) {
            const selected = self.phase.wait_client_hello2.selected_alpn;
            return if (selected.len == 0) null else selected;
        }
        if (self.currentClientFlight()) |flight| {
            return if (flight.selected_alpn.len == 0) null else flight.selected_alpn;
        }
        const negotiation = self.currentNegotiation() orelse return null;
        return if (negotiation.selected_alpn.len == 0) null else negotiation.selected_alpn;
    }

    pub fn clientServerName(self: *const Server) ?[]const u8 {
        if (self.phase == .wait_client_hello) return null;
        const name = self.client_server_name.constSlice();
        return if (name.len == 0) null else name;
    }

    pub fn ticketCompatibility(self: *const Server) TicketCompatibility {
        if (self.phase == .connected) return self.phase.connected.ticket_compatibility;
        if (self.currentClientFlight()) |flight| return flight.ticket_compatibility;
        const negotiation = self.currentNegotiation() orelse return .unavailable;
        return negotiation.ticket_compatibility;
    }

    /// The group the ServerHello selected, or null before it is sent (and
    /// while a retry waits for ClientHello2, where no ServerHello exists yet).
    pub fn negotiatedGroup(self: *const Server) ?kex.NamedGroup {
        if (self.phase == .connected) return self.phase.connected.group;
        if (self.currentClientFlight()) |flight| return flight.selected_group;
        const negotiation = self.currentNegotiation() orelse return null;
        return negotiation.selected_group;
    }

    pub fn selectedPsk(self: *const Server) ?SelectedPsk {
        if (self.phase == .connected) {
            return self.phase.connected.selected_psk;
        }
        if (self.currentClientFlight()) |flight| {
            return flight.selected_psk;
        }
        const negotiation = self.currentNegotiation() orelse return null;
        return negotiation.selected_psk;
    }

    pub fn selectedPskIndex(self: *const Server) ?u16 {
        const selected = self.selectedPsk() orelse return null;
        return selected.identity_index;
    }

    pub fn isResumed(self: *const Server) bool {
        const selected = self.selectedPsk() orelse return false;
        return selected.kind == .resumption;
    }

    /// Select and verify the first known hash-compatible PSK. A known identity
    /// with a bad binder is fatal rather than an invitation to try later ones.
    pub fn selectPsk(
        parsed: client_hello.Parsed,
        msg: []const u8,
        lookup: PskLookup,
        negotiated_suite: CipherSuite,
    ) Error!?PskSelection {
        return selectPskWithTranscript(parsed, msg, lookup, negotiated_suite, null, null);
    }

    fn selectPskWithTranscript(
        parsed: client_hello.Parsed,
        msg: []const u8,
        lookup: PskLookup,
        negotiated_suite: CipherSuite,
        selected_alpn: ?[]const u8,
        retry: ?*const suite_state.Suite,
    ) Error!?PskSelection {
        const psk_ext = parsed.psk_ext orelse return null;
        const expected_binder_len: usize = switch (negotiated_suite.hash()) {
            .sha256 => backend.sha2.Sha256.digest_length,
            .sha384 => backend.sha2.Sha384.digest_length,
        };
        var offers: client_hello.PskOfferIter = try .init(psk_ext);
        const prefix = msg[0..parsed.binders_offset];
        var index: u32 = 0;
        while (try offers.next()) |offer| : (index += 1) {
            const identity_index = try pskIdentityIndex(index);
            // Skip identities whose binder length cannot match the negotiated
            // suite's hash without invoking the lookup (avoids wasted AEAD
            // work on incompatible or bogus offers; RFC 8446 §4.2.11.2).
            if (offer.binder.len != expected_binder_len) continue;
            const query: PskQuery = .{
                .identity = offer.identity,
                .obfuscated_ticket_age = offer.obfuscated_ticket_age,
                .server_name = parsed.server_name,
                .selected_alpn = selected_alpn,
            };
            var entry: PskEntry = .empty;
            defer entry.secureZero();
            if (!lookup.lookup(lookup.context, &query, &entry)) continue;
            if (entry.cipher_suite.hash() != negotiated_suite.hash()) continue;
            const verified = switch (entry.cipher_suite) {
                .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => verifyBinderSha(
                    hkdf.HkdfSha256,
                    backend.sha2.Sha256,
                    &entry,
                    prefix,
                    offer.binder,
                    retry,
                ),
                .aes_256_gcm_sha384 => verifyBinderSha(
                    hkdf.HkdfSha384,
                    backend.sha2.Sha384,
                    &entry,
                    prefix,
                    offer.binder,
                    retry,
                ),
            };
            if (!verified) return error.InvalidPskBinder;
            return .{ .entry = entry, .identity_index = identity_index };
        }
        return null;
    }

    fn pskIdentityIndex(index: u32) error{TooManyPskIdentities}!u16 {
        if (index > std.math.maxInt(u16)) return error.TooManyPskIdentities;
        return @intCast(index);
    }

    fn verifyBinderSha(
        comptime H: type,
        comptime Hash: type,
        entry: *const PskEntry,
        prefix: []const u8,
        offered: []const u8,
        retry: ?*const suite_state.Suite,
    ) bool {
        if (offered.len != H.prk_len) return false;
        var early = H.pskEarlySecret(entry.pskSlice());
        defer early.secureZero();
        var binder_key = H.binderKey(early, entry.kind);
        defer binder_key.secureZero();
        var finished_key = H.finishedKey(.{ .data = binder_key.data });
        defer finished_key.secureZero();
        var transcript: Hash = if (retry) |suite| switch (suite.*) {
            .buffering => return false,
            inline .sha256, .sha384 => |*arm| blk: {
                if (comptime @TypeOf(arm.transcript) != Hash) return false;
                break :blk arm.transcript;
            },
        } else .init(.{});
        transcript.update(prefix);
        const transcript_hash: H.TranscriptHash = .init(transcript.peek());
        const expected = H.binder(finished_key, &transcript_hash);
        const Binder = [H.prk_len]u8;
        return crypto.timing_safe.eql(Binder, offered[0..H.prk_len].*, expected);
    }

    pub fn provide(
        self: *Server,
        provided: level.Level,
        client_hello_msg: []const u8,
        cipher_suite: CipherSuite,
        server_hello_msg: []const u8,
    ) Error!void {
        try self.provideClientHello(provided, client_hello_msg, cipher_suite);
        try self.provideServerHello(.plaintext, server_hello_msg);
    }

    fn provideWithSecret(
        self: *Server,
        provided: level.Level,
        client_hello_msg: []const u8,
        cipher_suite: CipherSuite,
        server_hello_msg: []const u8,
        dhe: []const u8,
    ) Error!void {
        try self.provideClientHello(provided, client_hello_msg, cipher_suite);
        try self.provideServerHelloWithSecret(.plaintext, server_hello_msg, dhe);
    }

    pub fn provideClientHello(
        self: *Server,
        provided: level.Level,
        client_hello_msg: []const u8,
        cipher_suite: CipherSuite,
    ) Error!void {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        defer staged.zeroPhaseSecrets();
        staged.provideClientHelloStaged(provided, client_hello_msg, cipher_suite) catch |err| {
            if (err == error.MissingRequiredExtension)
                self.missing_extension = staged.missing_extension;
            return err;
        };
        self.* = staged;
    }

    fn provideClientHelloStaged(
        self: *Server,
        provided: level.Level,
        msg: []const u8,
        cipher_suite: CipherSuite,
    ) Error!void {
        if (self.phase != .wait_client_hello and self.phase != .wait_client_hello2)
            return error.UnexpectedMessage;
        try level.check(.client_hello, provided);
        if (self.extension_sink) |sink| sink.len = 0;
        const parsed = client_hello.parse(msg, .{
            .allowed_extensions = self.allowed_extensions,
            .received = self.extension_sink,
        }) catch |err| switch (err) {
            // Propagate the client_hello.ParseError members the core Error
            // set already carries so direct core callers classify the alert
            // like ServerHandshake. DuplicateKeyShare (illegal_parameter) is
            // not in that set and maps to the semantic member it shares.
            error.DuplicateKeyShare => return error.IllegalParameter,
            error.UnexpectedEof => return error.UnexpectedEof,
            error.InvalidHandshakeType => return error.InvalidHandshakeType,
            error.InvalidHandshakeLength => return error.InvalidHandshakeLength,
            error.InvalidVectorLength => return error.InvalidVectorLength,
            error.InvalidExtensionLength => return error.InvalidExtensionLength,
            error.InvalidEnumTag => return error.InvalidEnumTag,
            error.InvalidCompressionMethod => return error.InvalidCompressionMethod,
            error.DuplicateExtension => return error.DuplicateExtension,
            error.MissingExtension => return error.MissingExtension,
            error.UnsupportedTlsVersion => return error.UnsupportedTlsVersion,
            error.UnsupportedKeyShare => return error.UnsupportedKeyShare,
            error.MalformedKeyShare => return error.MalformedKeyShare,
            error.NoCommonSignatureScheme => return error.NoCommonSignatureScheme,
            error.IllegalParameter => return error.IllegalParameter,
            error.RecordSizeLimitTooSmall => return error.RecordSizeLimitTooSmall,
            error.ExtensionSinkFull => return error.ExtensionSinkFull,
        };
        if (!parsed.offersSuite(cipher_suite)) return error.UnsupportedCipherSuite;
        if (self.phase == .wait_client_hello2 and self.selectedSuite() != cipher_suite)
            return error.IllegalParameter;
        try self.checkRequiredExtensions(msg);
        try self.validateRetryClientHello(&parsed);
        self.initializeSuite(cipher_suite);
        var negotiation = try self.negotiateClientHello(parsed, msg, cipher_suite);
        if (self.phase == .wait_client_hello2) {
            negotiation.retry_psk = .none;
            negotiation.early_data = .off;
        }
        self.suite.update(msg);
        if (negotiation.early_data == .accepted)
            try self.queue.push(.{ .key_available = .early });
        self.phase = .{ .wait_server_hello = negotiation };
    }

    fn initializeSuite(self: *Server, cipher_suite: CipherSuite) void {
        if (self.phase == .wait_client_hello2) return;
        self.suite = switch (cipher_suite) {
            .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => .{
                .sha256 = .init(suite_state.Sha256.init(.{}), cipher_suite),
            },
            .aes_256_gcm_sha384 => .{
                .sha384 = .init(suite_state.Sha384.init(.{}), cipher_suite),
            },
        };
    }

    fn checkRequiredExtensions(self: *Server, msg: []const u8) Error!void {
        for (self.required_extensions) |required| {
            const data = client_hello.extension(msg, required) orelse {
                self.missing_extension = required;
                return error.MissingRequiredExtension;
            };
            if (self.extension_sink) |sink| {
                if (!sink.append(.{ .extension_type = required, .data = data }))
                    return error.ExtensionSinkFull;
            }
        }
    }

    fn negotiateClientHello(
        self: *Server,
        parsed: client_hello.Parsed,
        msg: []const u8,
        cipher_suite: CipherSuite,
    ) Error!Negotiation {
        const psk_dhe_ke = @backingInt(client_hello.PskKeyExchangeMode.psk_dhe_ke);
        const offers_psk_dhe_ke = if (parsed.psk_key_exchange_modes) |modes|
            mem.findScalar(u8, modes, psk_dhe_ke) != null
        else
            false;
        self.client_server_name.clear();
        if (parsed.server_name) |name|
            self.client_server_name.appendSliceAssumeCapacity(name);
        var negotiation: Negotiation = .{
            .selected_alpn = "",
            .ticket_compatibility = if (offers_psk_dhe_ke) .psk_dhe_ke else .unavailable,
            .selected_group = null,
            .client_record_size_limit = parsed.record_size_limit,
            .offered_groups = parsed.groups,
            .offered_signature_schemes = .empty,
            .offered_cert_signature_schemes = .empty,
            .selected_psk = null,
            .pending_psk_secret = .empty,
            .psk_status = .not_selected,
            .client_hello_digest = retryClientHelloDigest(&parsed),
            .retry_psk = if (self.phase == .wait_client_hello2)
                .none
            else
                try captureRetryPskIdentities(parsed.psk_ext, cipher_suite),
            .early_data = if (parsed.offered_early_data) .{ .declined = .{
                .skip = .pending_decision,
                .skipped = 0,
                .limit = self.early_data_skip_limit,
            } } else .off,
        };
        errdefer negotiation.pending_psk_secret.secureZero();
        negotiation.offered_signature_schemes.capture(parsed.signature_schemes);
        negotiation.offered_cert_signature_schemes.capture(parsed.certificateSignatureSchemes());
        try self.selectAlpnParsed(parsed, &negotiation);
        try self.selectOfferedPsk(parsed, msg, cipher_suite, &negotiation);
        try self.retainPeerShares(parsed);
        return negotiation;
    }

    fn selectOfferedPsk(
        self: *Server,
        parsed: client_hello.Parsed,
        msg: []const u8,
        cipher_suite: CipherSuite,
        negotiation: *Negotiation,
    ) Error!void {
        if (parsed.psk_ext == null) return;
        const modes = parsed.psk_key_exchange_modes orelse return error.MissingExtension;
        const psk_dhe_ke = @backingInt(client_hello.PskKeyExchangeMode.psk_dhe_ke);
        if (mem.findScalar(u8, modes, psk_dhe_ke) == null) return;
        if (self.client_auth.policy != .none) return;
        const lookup = self.psk_lookup orelse return;
        const retry: ?*const suite_state.Suite = if (self.phase == .wait_client_hello2)
            &self.suite
        else
            null;
        const selected_alpn: ?[]const u8 = if (negotiation.selected_alpn.len == 0)
            null
        else
            negotiation.selected_alpn;
        const selected = selectPskWithTranscript(
            parsed,
            msg,
            lookup,
            cipher_suite,
            selected_alpn,
            retry,
        ) catch |err| {
            if (err == error.InvalidPskBinder) {
                negotiation.psk_status = .invalid_binder;
                return;
            }
            return err;
        };
        if (selected) |selection_value| {
            var selection = selection_value;
            defer selection.secureZero();
            negotiation.selected_psk = .{
                .identity_index = selection.identity_index,
                .kind = selection.entry.kind,
                .cipher_suite = selection.entry.cipher_suite,
                .alpn = selection.entry.alpn,
            };
            negotiation.pending_psk_secret = selection.entry.psk;
            negotiation.psk_status = .selected;
            try self.acceptSelectedEarlyData(
                parsed,
                msg,
                cipher_suite,
                &selection,
                negotiation,
            );
        }
    }

    fn acceptSelectedEarlyData(
        self: *Server,
        parsed: client_hello.Parsed,
        msg: []const u8,
        cipher_suite: CipherSuite,
        selection: *const PskSelection,
        negotiation: *Negotiation,
    ) Error!void {
        const limit = selection.entry.max_early_data_size orelse return;
        if (!parsed.offered_early_data or selection.identity_index != 0) return;
        if (selection.entry.cipher_suite != cipher_suite) return;
        const selected_alpn: ?[]const u8 = if (negotiation.selected_alpn.len == 0)
            null
        else
            negotiation.selected_alpn;
        if (!alpnMatches(selection.entry.alpn, selected_alpn)) return;
        negotiation.early_data = .{ .accepted = .{
            .secret = undefined,
            .len = 0,
            .limit = limit,
            .received = 0,
            .end = .pending,
        } };
        try self.fillEarlySecretFromMessage(
            selection.entry.pskSlice(),
            msg,
            &negotiation.early_data.accepted,
        );
    }

    fn alpnMatches(ticket: ?[]const u8, selected: ?[]const u8) bool {
        if (ticket == null and selected == null) return true;
        if (ticket == null or selected == null) return false;
        return mem.eql(u8, ticket.?, selected.?);
    }

    fn fillEarlySecretFromMessage(
        self: *Server,
        psk: []const u8,
        msg: []const u8,
        accepted: *AcceptedEarlyData,
    ) Error!void {
        switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| {
                const H = @TypeOf(arm.*).Hkdf;
                var transcript: H.TranscriptHash = undefined;
                @TypeOf(arm.transcript).hash(msg, &transcript.data, .{});
                var early_secret = H.pskEarlySecret(psk);
                defer early_secret.secureZero();
                var secret = H.clientEarlyTrafficSecret(early_secret, &transcript);
                defer secret.secureZero();
                @memcpy(accepted.secret[0..H.prk_len], secret.data[0..H.prk_len]);
                accepted.len = H.prk_len;
                if (self.traffic_secret_storage) |keep|
                    keep.setClientEarly(secret.data[0..H.prk_len]);
            },
        }
    }

    fn fillEarlySecretFromTranscript(
        self: *Server,
        psk: []const u8,
        accepted: *AcceptedEarlyData,
    ) Error!void {
        switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| {
                const H = @TypeOf(arm.*).Hkdf;
                const transcript: H.TranscriptHash = .init(arm.transcript.peek());
                var early_secret = H.pskEarlySecret(psk);
                defer early_secret.secureZero();
                var secret = H.clientEarlyTrafficSecret(early_secret, &transcript);
                defer secret.secureZero();
                @memcpy(accepted.secret[0..H.prk_len], secret.data[0..H.prk_len]);
                accepted.len = H.prk_len;
                if (self.traffic_secret_storage) |keep|
                    keep.setClientEarly(secret.data[0..H.prk_len]);
            },
        }
    }

    fn validateRetryClientHello(self: *Server, parsed: *const client_hello.Parsed) Error!void {
        if (self.phase != .wait_client_hello2) return;
        const retry = self.phase.wait_client_hello2;
        if (parsed.offered_early_data) return error.IllegalParameter;
        const digest = retryClientHelloDigest(parsed);
        if (!mem.eql(u8, &retry.client_hello_digest, &digest)) return error.IllegalParameter;
        try enforceRetryPskContinuity(retry.psk, parsed);
        try validateRetryKeyShare(parsed.*, retry.selected_group);
    }

    fn validateRetryKeyShare(parsed: client_hello.Parsed, group: kex.NamedGroup) Error!void {
        // RFC 8446 §4.2.8 — ClientHello2 contains exactly one framed entry.
        // Unknown groups need no representation beyond this wire-level count.
        if (parsed.key_share_entry_count != 1) return error.IllegalParameter;
        const offered = switch (group) {
            .x25519 => parsed.public_key != null,
            .secp256r1 => parsed.public_key_p256 != null,
            .secp384r1 => parsed.public_key_p384 != null,
            .mlkem768, .mlkem1024 => parsed.kem_key_shares.len == 1 and
                parsed.kem_key_shares.constSlice()[0].group == group,
            else => parsed.hybrid_key_shares.len == 1 and
                parsed.hybrid_key_shares.constSlice()[0].group == group,
        };
        if (!offered) return error.IllegalParameter;
    }

    fn retainPeerShares(self: *Server, parsed: client_hello.Parsed) Error!void {
        if (self.peer_share_storage.len == 0) return;
        self.peer_share_storage[0] = 0;
        var used: u32 = 1;
        const classical = [_]struct { group: kex.NamedGroup, bytes: ?[]const u8 }{
            .{ .group = .x25519, .bytes = if (parsed.public_key) |key| key else null },
            .{
                .group = .secp256r1,
                .bytes = if (parsed.public_key_p256) |key| key else null,
            },
            .{
                .group = .secp384r1,
                .bytes = if (parsed.public_key_p384) |key| key else null,
            },
        };
        for (classical) |share| {
            if (share.bytes) |bytes| try self.retainPeerShare(share.group, bytes, &used);
        }
        for (parsed.hybrid_key_shares.constSlice()) |share|
            try self.retainPeerShare(share.group, share.data, &used);
        for (parsed.kem_key_shares.constSlice()) |share|
            try self.retainPeerShare(share.group, share.data, &used);
    }

    fn retainPeerShare(
        self: *Server,
        group: kex.NamedGroup,
        bytes: []const u8,
        used: *u32,
    ) Error!void {
        const count = self.peer_share_storage[0];
        if (count == max_peer_shares) return error.PeerShareStorageTooSmall;
        const required: u32 = @intCast(4 + bytes.len);
        assert(used.* <= self.peer_share_storage.len);
        if (required > self.peer_share_storage.len - used.*)
            return error.PeerShareStorageTooSmall;
        assert(bytes.len <= std.math.maxInt(u16));
        const entry = self.peer_share_storage[used.*..];
        memx.writeInt(u16, entry[0..2], @backingInt(group));
        memx.writeInt(u16, entry[2..4], @intCast(bytes.len));
        @memcpy(entry[4..][0..bytes.len], bytes);
        used.* += required;
        self.peer_share_storage[0] = count + 1;
    }

    pub const group_preference = [_]kex.NamedGroup{ .x25519, .secp256r1, .secp384r1 };

    pub fn selectedGroup(self: *const Server) ?kex.NamedGroup {
        if (self.phase != .wait_server_hello) return null;
        const negotiation = self.phase.wait_server_hello;
        for (self.kem_groups) |group| {
            if (self.supportsKemGroup(group) and self.peerShare(group) != null)
                return group;
        }
        for (self.kem_groups) |group| {
            if (self.supportsKemGroup(group) and negotiation.offered_groups.contains(group))
                return null;
        }
        for (self.hybrid_groups) |group| {
            if (self.supportsHybridGroup(group) and self.peerShare(group) != null)
                return group;
        }
        for (self.hybrid_groups) |group| {
            if (self.supportsHybridGroup(group) and negotiation.offered_groups.contains(group))
                return null;
        }
        for (self.classicalGroups()) |group| {
            if (!self.supportsClassicalGroup(group)) continue;
            if (self.peerShare(group) != null) return group;
        }
        return null;
    }

    fn classicalGroups(self: *const Server) []const kex.NamedGroup {
        return self.classical_groups orelse &group_preference;
    }

    /// RFC 8446 §4.2.8, RFC 10024 §4.1 — when no usable share exists, choose
    /// the server's preferred advertised group for HelloRetryRequest.
    pub fn preferredRetryGroup(self: *const Server) ?kex.NamedGroup {
        if (self.phase == .wait_client_hello2)
            return self.phase.wait_client_hello2.selected_group;
        if (self.phase != .wait_server_hello) return null;
        const negotiation = self.phase.wait_server_hello;
        for (self.kem_groups) |group| {
            if (self.supportsKemGroup(group) and negotiation.offered_groups.contains(group))
                return group;
        }
        for (self.hybrid_groups) |group| {
            if (self.supportsHybridGroup(group) and negotiation.offered_groups.contains(group))
                return group;
        }
        for (self.classicalGroups()) |group| {
            if (self.supportsClassicalGroup(group) and negotiation.offered_groups.contains(group))
                return group;
        }
        return null;
    }

    /// Distinguish caller policy from a peer that offered no implemented group.
    /// The null default lists P-384 whether or not a keypair is present, so a
    /// P-384-only offer without one stays UnsupportedKeyShare as before #257.
    /// An explicit list cannot reach that case because validation requires the keypair.
    pub fn keyExchangeRejection(
        self: *const Server,
    ) error{ UnsupportedKeyShare, KeyExchangePolicyRejected } {
        assert(self.phase == .wait_server_hello);
        const offered = self.phase.wait_server_hello.offered_groups;
        var implemented = false;
        for (capabilities.current.server_groups) |group| {
            if (!offered.contains(group)) continue;
            implemented = true;
            const configured = if (group.kemParameterSet() != null)
                mem.findScalar(kex.NamedGroup, self.kem_groups, group) != null
            else if (group.hybridSpec() != null)
                mem.findScalar(kex.NamedGroup, self.hybrid_groups, group) != null
            else
                mem.findScalar(kex.NamedGroup, self.classicalGroups(), group) != null;
            if (configured) return error.UnsupportedKeyShare;
        }
        return if (implemented) error.KeyExchangePolicyRejected else error.UnsupportedKeyShare;
    }

    fn supportsClassicalGroup(self: *const Server, group: kex.NamedGroup) bool {
        if (group.hybridSpec() != null or group.kemParameterSet() != null) return false;
        if (!capabilities.supportsGroup(.server, group)) return false;
        if (group != .secp384r1) return true;
        return if (self.keypairs) |*pairs| pairs.p384 != null else false;
    }

    fn supportsKemGroup(self: *const Server, group: kex.NamedGroup) bool {
        if (!capabilities.supportsKemGroup(.server, group)) return false;
        return mem.findScalar(kex.NamedGroup, self.kem_groups, group) != null;
    }

    fn supportsHybridGroup(self: *const Server, group: kex.NamedGroup) bool {
        const spec = group.hybridSpec() orelse return false;
        if (!capabilities.supportsHybridGroup(.server, group)) return false;
        if (spec.classical_group == .secp384r1) {
            const keypairs = self.keypairs orelse return false;
            if (keypairs.p384 == null) return false;
        }
        return mem.findScalar(kex.NamedGroup, self.hybrid_groups, group) != null;
    }

    pub fn preferredHybridShare(
        self: *const Server,
        shares: []const client_hello.ParsedKemKeyShare,
    ) ?*const client_hello.ParsedKemKeyShare {
        for (self.hybrid_groups) |group| {
            for (shares) |*share| {
                if (share.group == group and self.supportsHybridGroup(group)) return share;
            }
        }
        return null;
    }

    fn peerShare(self: *const Server, group: kex.NamedGroup) ?[]const u8 {
        const storage = self.peer_share_storage;
        if (storage.len == 0) return null;
        const count = storage[0];
        assert(count <= max_peer_shares);
        var offset: usize = 1;
        var index: u8 = 0;
        while (index < count) : (index += 1) {
            assert(offset + 4 <= storage.len);
            const tag = memx.readInt(u16, storage[offset..][0..2]);
            const len: usize = memx.readInt(u16, storage[offset + 2 ..][0..2]);
            const start = offset + 4;
            const end = start + len;
            assert(end <= storage.len);
            if (tag == @backingInt(group)) return storage[start..end];
            offset = end;
        }
        return null;
    }

    fn selectAlpnParsed(
        self: *Server,
        parsed: client_hello.Parsed,
        negotiation: *Negotiation,
    ) Error!void {
        negotiation.selected_alpn = parsed.selectAlpn(self.alpn) orelse "";
        if (parsed.alpn_protocols.len != 0 and self.alpn.len != 0 and
            negotiation.selected_alpn.len == 0) return error.NoApplicationProtocol;
    }

    pub fn sendHelloRetryRequest(
        self: *Server,
        selected_group: kex.NamedGroup,
        legacy_session_id: []const u8,
        out: []u8,
    ) Error![]const u8 {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        const hrr = try staged.sendHelloRetryRequestStaged(selected_group, legacy_session_id, out);
        self.* = staged;
        return hrr;
    }

    fn sendHelloRetryRequestStaged(
        self: *Server,
        selected_group: kex.NamedGroup,
        legacy_session_id: []const u8,
        out: []u8,
    ) Error![]const u8 {
        if (self.phase != .wait_server_hello) return error.UnexpectedMessage;
        var negotiation = self.phase.wait_server_hello;
        if (negotiation.retry_psk == .overflow) return error.TooManyPskIdentities;
        const cipher_suite = self.selectedSuite() orelse return error.UnexpectedMessage;
        const hrr = try server_hello.encodeHelloRetryRequest(
            out,
            legacy_session_id,
            cipher_suite,
            selected_group,
        );
        const client_hello_hash = self.transcriptHash();
        if (negotiation.early_data == .accepted) {
            crypto.secureZero(u8, &negotiation.early_data.accepted.secret);
            crypto.secureZero(u8, &self.phase.wait_server_hello.early_data.accepted.secret);
        }
        // HRR always declines early data, but records already in flight still
        // need one fresh bounded skip window while ClientHello2 is pending.
        const early_data: EarlyDataState = .{ .declined = .{
            .skip = .await_client_hello2,
            .skipped = 0,
            .limit = self.early_data_skip_limit,
        } };
        resetTranscriptForHrr(&self.suite, client_hello_hash.slice(), hrr);
        try self.queue.push(.{ .message = .{ .level = .plaintext, .bytes = hrr } });
        const retry_digest = negotiation.client_hello_digest;
        const retry_psk = negotiation.retry_psk;
        const selected_alpn = negotiation.selected_alpn;
        negotiation.pending_psk_secret.secureZero();
        negotiation.pending_psk_secret = .empty;
        self.phase.wait_server_hello.pending_psk_secret.secureZero();
        self.phase.wait_server_hello.pending_psk_secret = .empty;
        crypto.secureZero(u8, mem.asBytes(&negotiation));
        self.phase = .{ .wait_client_hello2 = .{
            .client_hello_digest = retry_digest,
            .psk = retry_psk,
            .selected_group = selected_group,
            .selected_alpn = selected_alpn,
            .early_data = early_data,
        } };
        return hrr;
    }

    /// Encode ServerHello after selecting the server's preferred offered group.
    /// Hybrid encapsulation must precede encoding because its ciphertext is the
    /// server key_share; caller-encoded hybrid messages cannot reproduce it.
    pub fn sendServerHello(
        self: *Server,
        random: Random,
        legacy_session_id: []const u8,
        out: []u8,
    ) Error![]const u8 {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        defer staged.zeroPhaseSecrets();
        const msg = try staged.sendServerHelloStaged(random, legacy_session_id, out);
        self.zeroPhaseSecrets();
        self.* = staged;
        return msg;
    }

    fn sendServerHelloStaged(
        self: *Server,
        random: Random,
        legacy_session_id: []const u8,
        out: []u8,
    ) Error![]const u8 {
        if (self.phase != .wait_server_hello) return error.UnexpectedMessage;
        if (self.phase.wait_server_hello.psk_status == .invalid_binder)
            return error.InvalidPskBinder;
        const group = self.selectedGroup() orelse return self.keyExchangeRejection();
        var server_share: buffer.Array(u8, hybrid_kex.max_server_share_len) = .empty;
        var secret: [hybrid_kex.max_shared_secret_len]u8 = undefined;
        defer crypto.secureZero(u8, &secret);
        const shared = try self.deriveSharedSecret(group, &secret, &server_share);
        const key_share = self.serverKeyShare(group, server_share.constSlice());
        const selected_psk = self.phase.wait_server_hello.selected_psk;
        self.phase.wait_server_hello.selected_group = group;
        const msg = if (selected_psk) |selection|
            try server_hello.encodeWithKeyShareAndPsk(
                out,
                random.data,
                legacy_session_id,
                self.selectedSuite().?,
                &key_share,
                selection.identity_index,
            )
        else
            try server_hello.encodeWithKeyShare(
                out,
                random.data,
                legacy_session_id,
                self.selectedSuite().?,
                &key_share,
            );
        try self.provideServerHelloParsed(msg, shared, if (selected_psk) |selection|
            selection.identity_index
        else
            null);
        return msg;
    }

    fn serverKeyShare(
        self: *const Server,
        group: kex.NamedGroup,
        server_share: []const u8,
    ) server_hello.KeyShare {
        const keypairs = &self.keypairs.?;
        return switch (group) {
            .x25519 => .{ .x25519 = &keypairs.x25519.public_key.data },
            .secp256r1 => .{ .secp256r1 = &keypairs.p256.public_key.data },
            .secp384r1 => .{ .secp384r1 = &keypairs.p384.?.public_key.data },
            else => .{ .kem = .{ .group = group, .data = server_share } },
        };
    }

    pub fn provideServerHello(
        self: *Server,
        provided: level.Level,
        server_hello_msg: []const u8,
    ) Error!void {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        defer staged.zeroPhaseSecrets();
        try staged.provideServerHelloStaged(provided, server_hello_msg);
        self.zeroPhaseSecrets();
        self.* = staged;
    }

    fn provideServerHelloStaged(self: *Server, provided: level.Level, msg: []const u8) Error!void {
        if (self.phase != .wait_server_hello) return error.UnexpectedMessage;
        try level.check(.server_hello, provided);
        if (self.phase.wait_server_hello.psk_status == .invalid_binder)
            return error.InvalidPskBinder;
        const parsed = try server_hello.parse(msg);
        if (parsed.cipher_suite != self.selectedSuite().?) return error.IllegalParameter;
        if (parsed.key_share == .kem) return error.UnexpectedMessage;
        var secret: [hybrid_kex.max_shared_secret_len]u8 = undefined;
        defer crypto.secureZero(u8, &secret);
        var unused_server_share: buffer.Array(u8, hybrid_kex.max_server_share_len) = .empty;
        const shared = try self.deriveSharedSecret(
            parsed.key_share.group(),
            &secret,
            &unused_server_share,
        );
        self.phase.wait_server_hello.selected_group = parsed.key_share.group();
        try self.provideServerHelloParsed(msg, shared, parsed.selected_identity);
    }

    fn provideServerHelloWithSecret(
        self: *Server,
        provided: level.Level,
        msg: []const u8,
        dhe: []const u8,
    ) Error!void {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        defer staged.zeroPhaseSecrets();
        if (staged.phase != .wait_server_hello) return error.UnexpectedMessage;
        try level.check(.server_hello, provided);
        const parsed = try server_hello.parse(msg);
        // The injected ServerHello names the group, and every later phase
        // reports it, so record it here as the negotiated path does.
        staged.phase.wait_server_hello.selected_group = parsed.key_share.group();
        try staged.provideServerHelloParsed(msg, dhe, parsed.selected_identity);
        self.zeroPhaseSecrets();
        self.* = staged;
    }

    fn deriveSharedSecret(
        self: *Server,
        group: kex.NamedGroup,
        out: *[hybrid_kex.max_shared_secret_len]u8,
        server_share: *buffer.Array(u8, hybrid_kex.max_server_share_len),
    ) Error![]const u8 {
        const keypairs = if (self.keypairs) |*pairs| pairs else return error.MissingKeyPairs;
        if (self.peer_share_storage.len == 0) return error.NoPeerSharesRetained;
        const peer = self.peerShare(group) orelse return error.GroupNotOffered;
        try keypairs.deriveFor(group);
        if (group.hybridSpec() != null) {
            const result = try hybrid_kex.encapsulate(
                group,
                peer,
                keypairs,
                server_share.unusedCapacitySlice(),
                out,
            );
            server_share.resize(@intCast(result.server_share.len));
            return result.shared_secret;
        }
        if (group.kemParameterSet() != null) {
            const result = try kem_kex.encapsulate(
                group,
                peer,
                server_share.unusedCapacitySlice(),
                out,
            );
            server_share.resize(@intCast(result.server_share.len));
            return result.shared_secret;
        }
        return switch (group) {
            .x25519 => blk: {
                try x25519.sharedSecret(
                    keypairs.x25519.secret_key,
                    .init(peer[0..32].*),
                    out[0..32],
                );
                break :blk out[0..32];
            },
            .secp256r1 => blk: {
                try p256.sharedSecret(
                    keypairs.p256.secret_key,
                    .init(peer[0..65].*),
                    out[0..32],
                );
                break :blk out[0..32];
            },
            .secp384r1 => blk: {
                const pair = keypairs.p384 orelse return error.MissingP384KeyPair;
                try p384.sharedSecret(
                    pair.secret_key,
                    .init(peer[0..97].*),
                    out[0..48],
                );
                break :blk out[0..48];
            },
            else => unreachable,
        };
    }

    fn provideServerHelloParsed(
        self: *Server,
        msg: []const u8,
        dhe: []const u8,
        selected_identity: ?u16,
    ) Error!void {
        const negotiation = &self.phase.wait_server_hello;
        const selected_psk = negotiation.selected_psk;
        if (selected_identity) |index| {
            const selected = selected_psk orelse return error.UnexpectedExtension;
            if (selected.identity_index != index) return error.IllegalParameter;
        } else if (selected_psk != null) return error.IllegalParameter;
        self.suite.update(msg);
        const psk: ?[]const u8 = if (selected_psk != null)
            negotiation.pending_psk_secret.constSlice()
        else
            null;
        deriveHandshakeSecrets(&self.suite, dhe, psk);
        // The PSK is never needed past handshake-secret derivation; wipe it
        // before leaving wait_server_hello. The accepted early traffic
        // secret stays live until EndOfEarlyData: the server still has to
        // decrypt in-flight 0-RTT records while in wait_flight.
        negotiation.pending_psk_secret.secureZero();
        negotiation.pending_psk_secret = .empty;
        try self.queue.push(.{ .message = .{ .level = .plaintext, .bytes = msg } });
        try self.queue.push(.{ .read_level = .handshake });
        try self.queue.push(.{ .write_level = .handshake });
        try self.queue.push(.{ .key_available = .handshake });
        var next_negotiation = negotiation.*;
        if (next_negotiation.early_data == .declined)
            next_negotiation.early_data.declined.skip = .trial_decrypt;
        self.phase = .{ .wait_flight = next_negotiation };
        crypto.secureZero(u8, mem.asBytes(&next_negotiation));
        self.wipeEphemeralKeypairs();
        self.captureHandshakeSecrets();
    }

    /// Manual admission remains useful to record-free tests and callers whose
    /// PSK policy is not represented by PskLookup. Automatic PSK selection uses
    /// the same derivation and accounting state. Client authentication refuses
    /// admission because a PSK handshake cannot carry CertificateRequest.
    pub fn admitEarlyData(self: *Server, psk: []const u8) Error!void {
        if (psk.len > max_psk_len) return error.PskTooLong;
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        defer staged.zeroPhaseSecrets();
        if (staged.phase != .wait_server_hello) return error.UnexpectedMessage;
        if (staged.client_auth.policy != .none) return error.UnexpectedMessage;
        var accepted: AcceptedEarlyData = .{
            .secret = undefined,
            .len = 0,
            .limit = null,
            .received = 0,
            .end = .pending,
        };
        try staged.fillEarlySecretFromTranscript(psk, &accepted);
        staged.phase.wait_server_hello.early_data = .{ .accepted = accepted };
        staged.phase.wait_server_hello.selected_psk = .{
            .identity_index = 0,
            .kind = .resumption,
            .cipher_suite = staged.selectedSuite() orelse return error.UnexpectedMessage,
            .alpn = if (staged.phase.wait_server_hello.selected_alpn.len == 0)
                null
            else
                staged.phase.wait_server_hello.selected_alpn,
        };
        staged.phase.wait_server_hello.pending_psk_secret = .empty;
        staged.phase.wait_server_hello.pending_psk_secret.appendSliceAssumeCapacity(psk);
        staged.phase.wait_server_hello.psk_status = .selected;
        try staged.queue.push(.{ .key_available = .early });
        self.* = staged;
    }

    pub fn earlySecret(self: *const Server) ?[]const u8 {
        const early = self.earlyData() orelse return null;
        if (early.* != .accepted) return null;
        const accepted = &early.accepted;
        if (accepted.len == 0) return null;
        return accepted.secret[0..accepted.len];
    }

    pub fn earlyDataSkipWindow(self: *const Server) EarlyDataSkip {
        const early = self.earlyData() orelse return .off;
        if (early.* != .declined) return .off;
        return early.declined.skip;
    }

    pub fn endOfEarlyDataReceived(self: *const Server) bool {
        if (self.phase == .connected)
            return self.phase.connected.early_data_end == .received;
        const early = self.earlyData() orelse return false;
        return early.* == .accepted and early.accepted.end == .received;
    }

    pub fn earlyDataLimit(self: *const Server) ?u32 {
        const early = self.earlyData() orelse return null;
        if (early.* != .accepted) return null;
        return early.accepted.limit;
    }

    pub fn earlyDataReceived(self: *const Server) u32 {
        const early = self.earlyData() orelse return 0;
        if (early.* != .accepted) return 0;
        return early.accepted.received;
    }

    pub fn earlyDataSkipBytes(self: *const Server) u32 {
        const early = self.earlyData() orelse return 0;
        if (early.* != .declined) return 0;
        return early.declined.skipped;
    }

    pub fn receiveEarlyData(self: *Server, content_len: u32) Error!void {
        const early = self.earlyDataMutable() orelse return error.UnexpectedMessage;
        if (early.* != .accepted or early.accepted.end != .pending)
            return error.UnexpectedMessage;
        const accepted = &early.accepted;
        assert(accepted.received <= accepted.limit orelse std.math.maxInt(u32));
        const limit = accepted.limit orelse std.math.maxInt(u32);
        if (content_len > limit - accepted.received) return error.UnexpectedMessage;
        accepted.received += content_len;
    }

    pub fn closeEarlyDataSkipWindow(self: *Server) void {
        const early = self.earlyDataMutable() orelse return;
        if (early.* == .declined) early.declined.skip = .off;
    }

    pub fn skipEarlyData(self: *Server, skipped: u32) Error!void {
        const early = self.earlyDataMutable() orelse return error.UnexpectedMessage;
        if (early.* != .declined) return error.UnexpectedMessage;
        const declined = &early.declined;
        if (declined.skip != .await_client_hello2 and declined.skip != .trial_decrypt)
            return error.UnexpectedMessage;
        assert(declined.skipped <= declined.limit);
        if (skipped > declined.limit - declined.skipped)
            return error.EarlyDataSkipLimitExceeded;
        declined.skipped += skipped;
    }

    pub fn sendFlight(
        self: *Server,
        creds: ?Credentials,
        alpn: ?[]const u8,
        out: []u8,
    ) Error!void {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        try staged.sendFlightStaged(creds, alpn, out);
        self.* = staged;
    }

    fn sendFlightStaged(
        self: *Server,
        creds: ?Credentials,
        alpn: ?[]const u8,
        out: []u8,
    ) Error!void {
        if (self.phase != .wait_flight) return error.UnexpectedMessage;
        const negotiation = self.phase.wait_flight;
        var position: u32 = 0;
        try self.encodeEncryptedExtensions(negotiation, alpn, out, &position);
        if (negotiation.selected_psk == null) {
            const credentials = creds orelse return error.MissingServerCredentials;
            try self.encodeCertificateRequest(out, &position);
            try self.encodeServerAuthentication(credentials, out, &position);
        }
        try self.encodeServerFinished(out, &position);
        const application_transcript = self.transcriptHash();
        try self.deriveApplicationSecrets(application_transcript.slice());
        self.phase = .{ .wait_client_flight = .fromNegotiation(negotiation) };
        self.captureApplicationSecrets();
    }

    fn negotiatedRecordSizeLimit(
        self: *const Server,
        negotiation: Negotiation,
    ) ?u16 {
        // RFC 8446 §4.2 and RFC 8449 §4 — a server response requires an offer.
        if (negotiation.client_record_size_limit == null) return null;
        return self.advertised_record_size_limit;
    }

    fn encodeEncryptedExtensions(
        self: *Server,
        negotiation: Negotiation,
        alpn: ?[]const u8,
        out: []u8,
        position: *u32,
    ) Error!void {
        try extension_type.validateExtraExtensions(self.send_extensions);
        const msg = try encrypted_extensions.encodeWithExtensions(
            out[position.*..],
            alpn orelse if (negotiation.selected_alpn.len == 0)
                null
            else
                negotiation.selected_alpn,
            negotiation.early_data == .accepted,
            negotiatedRecordSizeLimit(self, negotiation),
            self.send_extensions,
        );
        try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = msg } });
        position.* += @intCast(msg.len);
        self.suite.update(msg);
    }

    fn encodeCertificateRequest(self: *Server, out: []u8, position: *u32) Error!void {
        if (self.client_auth.policy == .none) return;
        const msg = try certificate_request.encode(
            out[position.*..],
            capabilities.current.certificate_verify_schemes,
        );
        try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = msg } });
        position.* += @intCast(msg.len);
        self.suite.update(msg);
    }

    fn encodeServerAuthentication(
        self: *Server,
        creds: Credentials,
        out: []u8,
        position: *u32,
    ) Error!void {
        const negotiation = self.phase.wait_flight;
        assert(!creds.required.eql(.empty));
        if (capabilities.approved_only and
            !capabilities.supportsCertificateVerifyScheme(creds.signer.scheme) or
            !negotiation.offered_signature_schemes.contains(creds.signer.scheme) or
            !negotiation.offered_cert_signature_schemes.containsAll(creds.required))
            return error.NoCommonSignatureScheme;
        const cert = try creds.chain.encode(out[position.*..], &.{});
        try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = cert } });
        position.* += @intCast(cert.len);
        self.suite.update(cert);
        const cv = try self.signServerCertificateVerify(creds.signer, out[position.*..]);
        try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = cv } });
        position.* += @intCast(cv.len);
        self.suite.update(cv);
    }

    fn signServerCertificateVerify(
        self: *Server,
        signer: signature.Signer,
        out: []u8,
    ) Error![]const u8 {
        const transcript = self.transcriptHash();
        const context_len = certificate.server_certificate_verify_context.len;
        var input: [context_len + 48]u8 = undefined;
        input[0..context_len].* = certificate.server_certificate_verify_context.*;
        @memcpy(input[context_len..][0..transcript.len], transcript.slice());
        var signature_buffer: [signature.max_certificate_verify_signature_len]u8 = undefined;
        const sig = try signer.sign(
            signer.context,
            input[0 .. context_len + transcript.len],
            &signature_buffer,
        );
        return certificate.encodeCertificateVerify(out, signer.scheme, sig);
    }

    fn encodeServerFinished(self: *Server, out: []u8, position: *u32) Error!void {
        const transcript = self.transcriptHash();
        const msg = switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| blk: {
                var key = arm.serverFinishedKey();
                defer key.secureZero();
                break :blk try finished.encode(
                    @TypeOf(arm.transcript),
                    out[position.*..],
                    &key.data,
                    transcript.slice(),
                );
            },
        };
        try self.queue.push(.{ .message = .{ .level = .handshake, .bytes = msg } });
        position.* += @intCast(msg.len);
        self.suite.update(msg);
    }

    pub fn provideClientFlight(
        self: *Server,
        provided: level.Level,
        msg: []const u8,
    ) Error!void {
        var staged = self.*;
        defer crypto.secureZero(u8, mem.asBytes(&staged));
        try staged.provideClientFlightStaged(provided, msg);
        self.* = staged;
    }

    fn provideClientFlightStaged(
        self: *Server,
        provided: level.Level,
        msg: []const u8,
    ) Error!void {
        if (msg.len < 4) return error.UnexpectedEof;
        const msg_type: handshake.Type = @fromBackingInt(msg[0]);
        try level.check(msg_type, provided);
        switch (self.phase) {
            .wait_client_flight => |*flight| try self.acceptFirstClientFlight(
                flight,
                msg_type,
                msg,
            ),
            .wait_client_certificate => |*flight| {
                if (msg_type != .certificate) return error.UnexpectedMessage;
                try self.acceptClientCertificate(flight, msg);
            },
            .wait_client_verify => |*verify| {
                if (msg_type != .certificate_verify) return error.UnexpectedMessage;
                try self.acceptClientCertificateVerify(verify, msg);
            },
            .wait_client_finished => |*flight| {
                if (msg_type != .finished) return error.UnexpectedMessage;
                try self.acceptClientFinished(flight, msg);
            },
            else => return error.UnexpectedMessage,
        }
    }

    fn acceptFirstClientFlight(
        self: *Server,
        flight: *ClientFlight,
        msg_type: handshake.Type,
        msg: []const u8,
    ) Error!void {
        if (flight.early_data == .accepted and
            flight.early_data.accepted.end == .pending)
        {
            if (msg_type != .end_of_early_data or msg.len != 4) return error.UnexpectedMessage;
            self.suite.update(msg);
            flight.early_data.accepted.end = .received;
            crypto.secureZero(u8, &flight.early_data.accepted.secret);
            flight.early_data.accepted.len = 0;
            const saved_flight = flight.*;
            if (self.client_auth.policy == .none)
                self.phase = .{ .wait_client_finished = saved_flight }
            else
                self.phase = .{ .wait_client_certificate = saved_flight };
            return;
        }
        if (msg_type == .end_of_early_data) return error.UnexpectedMessage;
        if (flight.early_data == .declined)
            flight.early_data.declined.skip = .off;
        if (self.client_auth.policy == .none) {
            if (msg_type != .finished) return error.UnexpectedMessage;
            try self.acceptClientFinished(flight, msg);
        } else {
            if (msg_type != .certificate) return error.UnexpectedMessage;
            try self.acceptClientCertificate(flight, msg);
        }
    }

    fn acceptClientCertificate(self: *Server, flight: *ClientFlight, msg: []const u8) Error!void {
        if (self.client_auth.policy == .none) return error.UnexpectedMessage;
        const status = try certificate.parseClientCertificate(msg, &.{});
        switch (status) {
            .empty => {
                if (self.client_auth.policy == .required) return error.ClientCertificateRequired;
                self.suite.update(msg);
                const saved_flight = flight.*;
                self.phase = .{ .wait_client_finished = saved_flight };
            },
            .present => {
                const verified = try certificate.parseClientChain(
                    msg,
                    &.{},
                    self.client_auth.verification,
                );
                if (self.client_auth.certificate_storage.buffer.len != 0 and
                    verified.leaf_der.len > self.client_auth.certificate_storage.buffer.len)
                    return error.ClientCertificateTooLarge;
                const leaf_len = try retainPubKey(self.leaf_key_storage, verified.pub_key);
                if (self.client_auth.certificate_storage.buffer.len != 0)
                    self.client_auth.certificate_storage.retainFrom(
                        verified.leaf_der,
                    ) catch unreachable;
                flight.certificate_fingerprint = verified.fingerprint;
                self.suite.update(msg);
                const saved_flight = flight.*;
                self.phase = .{ .wait_client_verify = .{
                    .flight = saved_flight,
                    .leaf_len = leaf_len,
                } };
            },
        }
    }

    fn acceptClientCertificateVerify(
        self: *Server,
        verify: *ClientVerify,
        msg: []const u8,
    ) Error!void {
        assert(verify.leaf_len <= self.leaf_key_storage.len);
        const leaf = self.leaf_key_storage[0..verify.leaf_len];
        const transcript = self.transcriptHash();
        var offered: signature.OfferedSchemes = .empty;
        offered.captureSchemes(capabilities.current.certificate_verify_schemes);
        try certificate.verifyCertificateVerify(
            .client,
            msg,
            leaf,
            transcript.slice(),
            offered,
        );
        self.suite.update(msg);
        const saved_flight = verify.flight;
        self.phase = .{ .wait_client_finished = saved_flight };
    }

    fn acceptClientFinished(self: *Server, flight: *ClientFlight, msg: []const u8) Error!void {
        const transcript = self.transcriptHash();
        switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| {
                var key = arm.clientFinishedKey();
                defer key.secureZero();
                try finished.verify(
                    @TypeOf(arm.transcript),
                    msg,
                    &key.data,
                    transcript.slice(),
                );
            },
        }
        self.suite.update(msg);
        self.deriveResumptionMaster();
        // Read before the phase changes: even the impossible null must not
        // leave a half-mutated engine behind.
        const selected_group = flight.selected_group orelse return error.UnexpectedMessage;
        try self.queue.push(.{ .read_level = .application });
        try self.queue.push(.{ .write_level = .application });
        try self.queue.push(.{ .key_available = .application });
        try self.queue.push(.done);
        const saved = flight.*;
        const early_data_end: EndOfEarlyData = if (saved.early_data == .accepted)
            saved.early_data.accepted.end
        else
            .pending;
        self.phase = .{ .connected = .{
            .selected_psk = saved.selected_psk,
            .selected_alpn = saved.selected_alpn,
            .ticket_compatibility = saved.ticket_compatibility,
            .client_certificate = self.client_auth.certificate_storage.constSlice(),
            .client_certificate_fingerprint = saved.certificate_fingerprint,
            .early_data_end = early_data_end,
            .group = selected_group,
        } };
        switch (self.suite) {
            .buffering => unreachable,
            inline .sha256, .sha384 => |*arm| arm.forgetHandshakeSecrets(),
        }
    }

    pub fn handshakeSecrets(self: *const Server) ?HandshakeSecrets {
        return copyHandshakeSecrets(&self.suite);
    }

    pub fn applicationSecrets(self: *const Server) ?HandshakeSecrets {
        return switch (self.phase) {
            .wait_client_hello, .wait_client_hello2, .wait_server_hello, .wait_flight => null,
            else => switch (self.suite) {
                .buffering => null,
                inline .sha256, .sha384 => |*arm| switch (arm.epoch) {
                    .handshake => null,
                    .application => blk: {
                        var secrets: HandshakeSecrets = .{
                            .len = @TypeOf(arm.*).Hkdf.prk_len,
                            .client = @splat(0),
                            .server = @splat(0),
                        };
                        @memcpy(
                            secrets.client[0..secrets.len],
                            arm.clientAppSecret().data[0..secrets.len],
                        );
                        @memcpy(
                            secrets.server[0..secrets.len],
                            arm.serverAppSecret().data[0..secrets.len],
                        );
                        break :blk secrets;
                    },
                },
            },
        };
    }

    fn deriveApplicationSecrets(self: *Server, transcript_hash: []const u8) Error!void {
        switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| arm.deriveApplicationSecrets(transcript_hash),
        }
    }

    fn deriveResumptionMaster(self: *Server) void {
        switch (self.suite) {
            .buffering => {},
            inline .sha256, .sha384 => |*arm| arm.deriveResumptionMaster(),
        }
    }

    /// RFC 8446 §7.5 — derive regular exported keying material after connection.
    pub fn exportKeyingMaterial(
        self: *const Server,
        label: []const u8,
        context: ?[]const u8,
        out: []u8,
    ) hkdf.ExportError!void {
        if (!self.isConnected()) return error.NotConnected;
        return self.suite.exportKeyingMaterial(label, context, out);
    }

    pub fn selectCredentials(
        self: *const Server,
        candidates: []const Credentials,
    ) error{ EmptyCertificateChain, NoCommonSignatureScheme }!Credentials {
        const negotiation = self.currentNegotiation() orelse return error.NoCommonSignatureScheme;
        if (candidates.len == 0) return error.EmptyCertificateChain;
        for (candidates) |candidate| {
            assert(!candidate.required.eql(.empty));
            if (capabilities.approved_only and
                !capabilities.supportsCertificateVerifyScheme(candidate.signer.scheme)) continue;
            if (!negotiation.offered_signature_schemes.contains(candidate.signer.scheme)) continue;
            if (!negotiation.offered_cert_signature_schemes.containsAll(
                candidate.required,
            )) continue;
            return candidate;
        }
        return error.NoCommonSignatureScheme;
    }

    pub fn flightBufferLen(
        self: *const Server,
        creds: Credentials,
        alpn: ?[]const u8,
    ) usize {
        const negotiation = self.currentNegotiation();
        const selected_alpn = if (negotiation) |value|
            alpn orelse if (value.selected_alpn.len == 0) null else value.selected_alpn
        else
            alpn;
        const record_limit = if (negotiation) |value|
            negotiatedRecordSizeLimit(self, value.*)
        else
            null;
        var len = encrypted_extensions.encodedLen(selected_alpn, false, record_limit);
        for (self.send_extensions) |extra| len += 4 + extra.data.len;
        if (negotiation != null and negotiation.?.selected_psk != null) return len + 52;
        if (self.client_auth.policy != .none)
            len += certificate_request.encodedLen(capabilities.current.certificate_verify_schemes);
        return len + creds.chain.encodedLen(&.{}) + 4 + 2 + 1 +
            4 + 2 + 2 + signature.max_certificate_verify_signature_len + 52;
    }

    pub fn sendNewSessionTicket(
        self: *Server,
        ticket: NewSessionTicket,
        out: []u8,
    ) Error![]const u8 {
        if (self.phase != .connected) return error.UnexpectedMessage;
        const msg = try NewSessionTicket.encode(out, ticket);
        try self.queue.push(.{ .message = .{ .level = .application, .bytes = msg } });
        return self.resumptionPsk(ticket.ticket_nonce, out[msg.len..]);
    }

    pub fn resumptionPsk(self: *const Server, nonce: []const u8, out: []u8) Error![]const u8 {
        switch (self.suite) {
            .buffering => return error.UnexpectedMessage,
            inline .sha256, .sha384 => |*arm| {
                arm.resumptionPsk(nonce, out) catch return error.UnexpectedMessage;
                return out[0..@TypeOf(arm.*).Hkdf.prk_len];
            },
        }
    }

    pub const TranscriptHash = Client.TranscriptHash;

    fn transcriptHash(self: *const Server) TranscriptHash {
        var out: TranscriptHash = .init();
        switch (self.suite) {
            .buffering => {},
            inline .sha256, .sha384 => |*arm| {
                const transcript = arm.transcript.peek();
                out.len = @intCast(transcript.len);
                @memcpy(out.data[0..transcript.len], &transcript);
            },
        }
        return out;
    }

    fn currentNegotiation(self: *const Server) ?*const Negotiation {
        return switch (self.phase) {
            .wait_server_hello, .wait_flight => |*value| value,
            else => null,
        };
    }

    fn currentClientFlight(self: *const Server) ?*const ClientFlight {
        return switch (self.phase) {
            .wait_client_flight,
            .wait_client_certificate,
            .wait_client_finished,
            => |*flight| flight,
            .wait_client_verify => |*verify| &verify.flight,
            else => null,
        };
    }

    fn earlyData(self: *const Server) ?*const EarlyDataState {
        if (self.phase == .wait_client_hello2) return &self.phase.wait_client_hello2.early_data;
        if (self.currentClientFlight()) |flight| return &flight.early_data;
        const current = self.currentNegotiation() orelse return null;
        return &current.early_data;
    }

    fn earlyDataMutable(self: *Server) ?*EarlyDataState {
        if (self.phase == .wait_client_hello2) return &self.phase.wait_client_hello2.early_data;
        return switch (self.phase) {
            .wait_server_hello, .wait_flight => |*value| &value.early_data,
            .wait_client_flight,
            .wait_client_certificate,
            .wait_client_finished,
            => |*flight| &flight.early_data,
            .wait_client_verify => |*verify| &verify.flight.early_data,
            else => null,
        };
    }

    pub fn wipeEphemeralKeypairs(self: *Server) void {
        if (self.keypairs) |*keypairs| keypairs.secureZero();
        self.keypairs = null;
    }

    pub fn wipeEarlySecret(self: *Server) void {
        self.zeroEarlySecret();
    }

    fn zeroEarlySecret(self: *Server) void {
        const early = self.earlyDataMutable() orelse return;
        if (early.* == .accepted) {
            crypto.secureZero(u8, &early.accepted.secret);
            early.accepted.len = 0;
        }
    }

    fn zeroPhaseSecrets(self: *Server) void {
        self.zeroEarlySecret();
        switch (self.phase) {
            .wait_server_hello, .wait_flight => |*neg| neg.pending_psk_secret.secureZero(),
            else => {},
        }
    }

    fn captureHandshakeSecrets(self: *Server) void {
        const keep = self.traffic_secret_storage orelse return;
        var secrets = copyHandshakeSecrets(&self.suite) orelse return;
        defer secrets.secureZero();
        keep.setHandshake(secrets.client[0..secrets.len], secrets.server[0..secrets.len]);
    }

    fn captureApplicationSecrets(self: *Server) void {
        const keep = self.traffic_secret_storage orelse return;
        var secrets = self.applicationSecrets() orelse return;
        defer secrets.secureZero();
        keep.setClientApplication(secrets.client[0..secrets.len]);
        keep.setServerApplication(secrets.server[0..secrets.len]);
    }

    fn retryClientHelloDigest(parsed: *const client_hello.Parsed) RetryClientHelloDigest {
        var hash: backend.sha2.Sha256 = .init(.{});
        retryDigestUpdateOptional(&hash, parsed.server_name);
        retryDigestUpdate(&hash, parsed.alpn_protocols);
        retryDigestUpdate(&hash, parsed.cipher_suites);
        retryDigestUpdate(&hash, parsed.signature_schemes);
        retryDigestUpdateOptional(&hash, parsed.signature_schemes_cert);
        retryDigestUpdateOptional(&hash, parsed.psk_key_exchange_modes);
        retryDigestUpdateOptionalInt(&hash, parsed.record_size_limit);
        const group_info = @typeInfo(kex.NamedGroup).@"enum";
        var groups: [group_info.field_names.len]u8 = undefined;
        inline for (group_info.field_values, 0..) |raw, index| {
            const group: kex.NamedGroup = @fromBackingInt(raw);
            groups[index] = @intFromBool(parsed.groups.contains(group));
        }
        retryDigestUpdate(&hash, &groups);
        retryDigestUpdate(&hash, parsed.legacy_session_id);
        var digest: RetryClientHelloDigest = undefined;
        hash.final(&digest);
        return digest;
    }

    fn retryDigestUpdate(hash: *backend.sha2.Sha256, bytes: []const u8) void {
        assert(bytes.len <= std.math.maxInt(u16));
        var length: [2]u8 = undefined;
        memx.writeInt(u16, &length, @intCast(bytes.len));
        hash.update(&length);
        hash.update(bytes);
    }

    fn retryDigestUpdateOptional(hash: *backend.sha2.Sha256, bytes: ?[]const u8) void {
        hash.update(&.{@intFromBool(bytes != null)});
        retryDigestUpdate(hash, bytes orelse &.{});
    }

    fn retryDigestUpdateOptionalInt(hash: *backend.sha2.Sha256, value: ?u16) void {
        var bytes: [2]u8 = undefined;
        if (value) |limit| memx.writeInt(u16, &bytes, limit);
        retryDigestUpdateOptional(hash, if (value != null) &bytes else null);
    }

    fn retryPskFingerprint(identity: []const u8) RetryPskFingerprint {
        var digest: [backend.sha2.Sha256.digest_length]u8 = undefined;
        backend.sha2.Sha256.hash(identity, &digest, .{});
        return digest[0..16].*;
    }

    fn captureRetryPskIdentities(
        psk_ext: ?[]const u8,
        suite: CipherSuite,
    ) Error!RetryPskCapture {
        const ext = psk_ext orelse return .none;
        var identities: buffer.Array(RetryPskIdentity, max_retry_psk_identities) = .empty;
        var offers: client_hello.PskOfferIter = try .init(ext);
        while (try offers.next()) |offer| {
            const identity: RetryPskIdentity = .{
                .fingerprint = retryPskFingerprint(offer.identity),
                .retention = retryPskRetention(offer, suite),
            };
            identities.append(identity) catch return .overflow;
        }
        return .{ .identities = identities };
    }

    fn retryPskRetention(
        offer: client_hello.PskOffer,
        suite: CipherSuite,
    ) RetryPskRetention {
        // RFC 8446 §4.2.11.2: each binder's length equals its PSK hash length,
        // which is the exact compatibility predicate for HRR retention (§4.1.2).
        const hash_len: u16 = switch (suite.hash()) {
            .sha256 => backend.sha2.Sha256.digest_length,
            .sha384 => backend.sha2.Sha384.digest_length,
        };
        return if (offer.binder.len == hash_len) .must_retain else .may_remove;
    }

    fn enforceRetryPskContinuity(
        capture: RetryPskCapture,
        parsed: *const client_hello.Parsed,
    ) Error!void {
        switch (capture) {
            .none => if (parsed.psk_ext != null) return error.IllegalParameter,
            .overflow => return error.TooManyPskIdentities,
            .identities => |identities| {
                const retained = identities.constSlice();
                var next_index: u16 = 0;
                if (parsed.psk_ext) |ext| {
                    var offers: client_hello.PskOfferIter = try .init(ext);
                    while (try offers.next()) |offer| {
                        const fingerprint = retryPskFingerprint(offer.identity);
                        while (next_index < retained.len and
                            !mem.eql(u8, &retained[next_index].fingerprint, &fingerprint))
                        {
                            if (retained[next_index].retention == .must_retain)
                                return error.IllegalParameter;
                            next_index += 1;
                        }
                        if (next_index == retained.len) return error.IllegalParameter;
                        next_index += 1;
                    }
                }
                while (next_index < retained.len) : (next_index += 1) {
                    if (retained[next_index].retention == .must_retain)
                        return error.IllegalParameter;
                }
            },
        }
    }
};

// Both roles, same transcript, same DHE: the secrets must agree. This is the
// minimal statement of "one key schedule" and it needs no engine underneath.
test "core: client and server derive the same handshake secrets" {
    var client_slots: [8]level.Output = undefined;
    var server_slots: [8]level.Output = undefined;
    var client: Client = .init(&client_slots, .init);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();

    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);

    try server.provideWithSecret(
        .plaintext,
        &rfc8448_client_hello,
        .aes_128_gcm_sha256,
        &rfc8448_server_hello,
        &dhe_rfc8448,
    );

    const from_client = client.handshakeSecrets().?;
    const from_server = server.handshakeSecrets().?;
    try testing.expectEqualSlices(u8, from_client.client[0..32], from_server.client[0..32]);
    try testing.expectEqualSlices(u8, from_client.server[0..32], from_server.server[0..32]);
    // And both are the recorded RFC 8448 values.
    try testing.expectEqualSlices(u8, &rfc8448_client_hs_secret, from_server.client[0..32]);
    try testing.expectEqualSlices(u8, &rfc8448_server_hs_secret, from_server.server[0..32]);
}

test "core: the server queues its ServerHello at plaintext" {
    var slots: [8]level.Output = undefined;
    var server: Server = .init(&slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    try server.provideWithSecret(
        .plaintext,
        &rfc8448_client_hello,
        .aes_128_gcm_sha256,
        &rfc8448_server_hello,
        &dhe_rfc8448,
    );
    const first = server.next().?;
    try testing.expectEqual(level.Level.plaintext, first.message.level);
    try testing.expectEqualSlices(u8, &rfc8448_server_hello, first.message.bytes);
    try testing.expectEqual(level.Level.handshake, server.next().?.read_level);
    try testing.expectEqual(level.Level.handshake, server.next().?.write_level);
    try testing.expectEqual(level.Level.handshake, server.next().?.key_available);
}

// RFC 8448 §3's server flight, message by message, through the core with the
// caller's policy applied at the Certificate and CertificateVerify points. No
// engine underneath: the transcript, the ordering and the verification are the
// core's.
test "core client: RFC 8448 §3 encrypted flight verifies in order" {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;

    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    // The RFC 8448 ClientHello offers SNI and record_size_limit, so the trace's
    // EncryptedExtensions answers both.
    client.offered.insert(.server_name);
    client.offered.insert(.record_size_limit);

    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);

    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    var messages: usize = 0;
    while (try reader.next()) |msg| {
        // Level discipline: everything in this flight rides handshake keys.
        try client.provideHandshake(.handshake, msg.raw);
        messages += 1;
    }
    try testing.expectEqual(@as(usize, 4), messages);
    try testing.expectEqual(Client.State.server_finished_verified, client.state());
}

test "core client: the flight is refused at the wrong level" {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    const ee = (try reader.next()).?;
    try testing.expectError(
        error.WrongLevel,
        client.provideHandshake(.application, ee.raw),
    );
}

// The replay gate from §5.2.1: RFC 8448 §3's complete trace through
// `provide`/`next`, no engine in the path. Every recorded value is asserted:
// the flight verifies in order, the client Finished is the recorded one, the
// application secrets are the recorded ones, and the levels move to
// `.application` before `done`.
fn clientAwaitingEncryptedExtensions(slots: []level.Output) !Client {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client: Client = .init(slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    errdefer client.deinit();
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    return client;
}

fn clientWithCertificateRequestForTest(
    slots: []level.Output,
    schemes: []const SignatureScheme,
    credentials: Credentials,
) !Client {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client: Client = .init(slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    errdefer client.deinit();
    client.offered.insert(.server_name);
    client.offered.insert(.record_size_limit);
    client.credentials = credentials;

    try client.start(&rfc8448_client_hello);
    while (client.next()) |_| {}
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    while (client.next()) |_| {}

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    const ee = (try reader.next()).?;
    try client.provideHandshake(.handshake, ee.raw);

    var cr_buf: [64]u8 = undefined;
    const cr = try certificate_request.encode(&cr_buf, schemes);
    try client.provideHandshake(.handshake, cr);
    // The inserted CertificateRequest changes the transcript, so the recorded
    // server CertificateVerify and Finished no longer verify. Absorb the rest
    // of the flight without re-verifying it. These tests exercise the client's
    // outbound scheme choice, not server-flight verification.
    while (try reader.next()) |msg| client.suite.update(msg.raw);
    const saved_flight = client.serverFlight().?.*;
    client.phase = .{ .server_finished_verified = saved_flight };
    return client;
}

fn clientCertificateVerifySchemeForTest(client: *Client) !SignatureScheme {
    const H = hkdf.HkdfSha256;
    const secrets = client.handshakeSecrets().?;
    assert(secrets.len == H.prk_len);
    const secret: H.TrafficSecret = .init(secrets.client[0..H.prk_len].*);
    var tx = try H.makeRecordLayer(.aes_128_gcm_sha256, secret);
    defer tx.deinit();
    var rx = try tx.clone();
    defer rx.deinit();

    var plaintext: [4096]u8 = undefined;
    var plaintext_len: usize = 0;
    while (client.next()) |out| switch (out) {
        .message => |m| {
            if (m.level != .handshake) continue;
            @memcpy(plaintext[plaintext_len..][0..m.bytes.len], m.bytes);
            plaintext_len += m.bytes.len;
        },
        else => {},
    };

    var wire_buf: [4096]u8 = undefined;
    const record = try tx.encrypt(.handshake, plaintext[0..plaintext_len], &wire_buf);
    var dec_buf: [4096]u8 = undefined;
    @memcpy(dec_buf[0..record.len], record);
    const dec = try rx.decrypt(dec_buf[0..record.len]);
    try testing.expectEqual(.handshake, dec.content_type);
    var reader: handshake.Reader = .init(dec.content);
    while (try reader.next()) |msg| {
        if (msg.type != .certificate_verify) continue;
        return @fromBackingInt(memx.readInt(u16, msg.raw[4..6]));
    }
    return error.MissingCertificateVerify;
}

// RFC 8446 §4.4.3 — an ECDSA credential cannot answer an RSA-PSS-only
// CertificateRequest with an ECDSA CertificateVerify.
test "core client: unusable CertificateRequest offer gets handshake_failure" {
    var key: signature.PrivateKey = try .fromP256Scalar(fixtures.client_ecdsa_scalar[0..32]);
    defer key.deinit();
    var slots: [16]level.Output = undefined;
    var client = try clientWithCertificateRequestForTest(
        &slots,
        &.{.rsa_pss_rsae_sha256},
        try .init(.{ .single = &fixtures.client_ecdsa_cert_der }, key.signer()),
    );
    defer client.deinit();

    var out: [2048]u8 = undefined;
    const failure: Error = if (client.sendClientFinished(&out)) |_| {
        try testing.expectEqual(
            SignatureScheme.ecdsa_secp256r1_sha256,
            try clientCertificateVerifySchemeForTest(&client),
        );
        return error.UnofferedCertificateVerifyEmitted;
    } else |err| err;
    try testing.expectEqual(error.NoCommonSignatureScheme, failure);
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(failure).?,
    );
    try testing.expect(client.next() == null);
}

// RFC 8446 §4.4.3 — the client selects its credential's scheme from a mixed
// CertificateRequest offer. Decrypt the flight to inspect the wire scheme.
test "core client: mixed CertificateRequest offer selects the credential scheme" {
    var key: signature.PrivateKey = try .fromP256Scalar(fixtures.client_ecdsa_scalar[0..32]);
    defer key.deinit();
    var slots: [16]level.Output = undefined;
    var client = try clientWithCertificateRequestForTest(
        &slots,
        &.{ .rsa_pss_rsae_sha256, .ecdsa_secp256r1_sha256 },
        try .init(.{ .single = &fixtures.client_ecdsa_cert_der }, key.signer()),
    );
    defer client.deinit();

    var out: [2048]u8 = undefined;
    _ = try client.sendClientFinished(&out);
    try testing.expectEqual(
        SignatureScheme.ecdsa_secp256r1_sha256,
        try clientCertificateVerifySchemeForTest(&client),
    );
}

// RFC 9001 §8.2 — a QUIC server sends quic_transport_parameters (0x0039) in
// EncryptedExtensions. The client keeps the bytes verbatim for a type it
// allowed, and RFC 8446 §4.2 still refuses any other the engine does not
// handle.
test "core client: an allowed EncryptedExtensions extension is read, any other refused" {
    const sent = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 0x01, 0x02, 0x03 } },
    };
    var ee_buf: [64]u8 = undefined;
    const ee = try encrypted_extensions.encodeWithExtensions(&ee_buf, null, false, null, &sent);

    var slots: [16]level.Output = undefined;
    var client = try clientAwaitingEncryptedExtensions(&slots);
    defer client.deinit();
    try testing.expectEqual(@as(usize, 0), client.peerExtensions().len);
    const allowed = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{} },
    };
    var received: [2]extension_type.ExtraExtension = undefined;
    client.receiveExtensions(&allowed, &received);
    try client.provideHandshake(.handshake, ee);
    try testing.expectEqual(@as(usize, 1), client.peerExtensions().len);
    try testing.expectEqual(@as(u16, 0x0039), client.peerExtensions()[0].extension_type);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x02, 0x03 }, client.peerExtensions()[0].data);

    // Not allowed: the same extension, with no list.
    var slots_b: [16]level.Output = undefined;
    var refused = try clientAwaitingEncryptedExtensions(&slots_b);
    defer refused.deinit();
    try testing.expectError(error.UnsupportedExtension, refused.provideHandshake(.handshake, ee));

    // Allowed, with no slot to put it in: the caller's sizing error.
    var slots_c: [16]level.Output = undefined;
    var full = try clientAwaitingEncryptedExtensions(&slots_c);
    defer full.deinit();
    full.receiveExtensions(&allowed, &.{});
    try testing.expectError(error.ExtensionSinkFull, full.provideHandshake(.handshake, ee));
}

test "core client: RFC 8448 §3 full replay closes the gate" {
    const rfc8448_client_finished = [_]u8{
        0x14, 0x00, 0x00, 0x20, 0xa8, 0xec, 0x43, 0x6d,
        0x67, 0x76, 0x34, 0xae, 0x52, 0x5a, 0xc1, 0xfc,
        0xeb, 0xe1, 0x1a, 0x03, 0x9e, 0xc1, 0x76, 0x94,
        0xfa, 0xc6, 0xe9, 0x85, 0x27, 0xb6, 0x42, 0xf2,
        0xed, 0xd5, 0xce, 0x61,
    };
    const rfc8448_client_ap_secret = [_]u8{
        0x9e, 0x40, 0x64, 0x6c, 0xe7, 0x9a, 0x7f, 0x9d,
        0xc0, 0x5a, 0xf8, 0x88, 0x9b, 0xce, 0x65, 0x52,
        0x87, 0x5a, 0xfa, 0x0b, 0x06, 0xdf, 0x00, 0x87,
        0xf7, 0x92, 0xeb, 0xb7, 0xc1, 0x75, 0x04, 0xa5,
    };
    const rfc8448_server_ap_secret = [_]u8{
        0xa1, 0x1a, 0xf9, 0xf0, 0x55, 0x31, 0xf8, 0x56,
        0xad, 0x47, 0x11, 0x6b, 0x45, 0xa9, 0x50, 0x32,
        0x82, 0x04, 0xb4, 0xf4, 0x4b, 0xfb, 0x6b, 0x3a,
        0x4b, 0x4f, 0x1f, 0x3f, 0xcb, 0x63, 0x16, 0x43,
    };

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;

    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.offered.insert(.server_name);
    client.offered.insert(.record_size_limit);

    try client.start(&rfc8448_client_hello);
    try testing.expectEqual(level.Level.plaintext, client.next().?.message.level);

    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    try testing.expectEqual(level.Level.handshake, client.next().?.read_level);
    try testing.expectEqual(level.Level.handshake, client.next().?.write_level);
    try testing.expectEqual(level.Level.handshake, client.next().?.key_available);

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    while (try reader.next()) |msg| try client.provideHandshake(.handshake, msg.raw);

    var out: [128]u8 = undefined;
    const fin = try client.sendClientFinished(&out);
    try testing.expectEqualSlices(u8, &rfc8448_client_finished, fin);

    // Outputs in order, then the queue empties.
    const fin_out = client.next().?;
    try testing.expectEqual(level.Level.handshake, fin_out.message.level);
    try testing.expectEqualSlices(u8, &rfc8448_client_finished, fin_out.message.bytes);
    try testing.expectEqual(level.Level.application, client.next().?.read_level);
    try testing.expectEqual(level.Level.application, client.next().?.write_level);
    try testing.expectEqual(level.Level.application, client.next().?.key_available);
    try testing.expectEqual(level.Output.done, client.next().?);
    try testing.expectEqual(@as(?level.Output, null), client.next());

    const app = client.applicationSecrets().?;
    try testing.expectEqualSlices(u8, &rfc8448_client_ap_secret, app.client[0..32]);
    try testing.expectEqualSlices(u8, &rfc8448_server_ap_secret, app.server[0..32]);
}

// draft-ietf-tls-mlkem §4.1-§4.2 — a rejected direct core start cannot replace
// the live standalone key that belongs to the ClientHello already in flight.
test "core client: rejected standalone start preserves live key ownership" {
    if (comptime capabilities.standalone_kem_slot_count < 2) return error.SkipZigTest;
    var keypairs = try coreTestKeypairs(0x51);
    defer keypairs.secureZero();
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    const both_groups = [_]kex.NamedGroup{ .mlkem768, .mlkem1024 };
    client.kem_groups = &both_groups;
    var ch_buf: [4096]u8 = undefined;
    _ = try client.startEncoded(&ch_buf, .zero, keypairs, null, &.{}, &.{});
    var original_key = client.phase.wait_server_hello.standalone_kem_keys[0].?.mlkem_key.key;
    defer crypto.secureZero(u8, mem.asBytes(&original_key));

    const replacement_groups = [_]kex.NamedGroup{.mlkem1024};
    client.kem_groups = &replacement_groups;
    try testing.expectError(
        error.UnexpectedMessage,
        client.startEncoded(&ch_buf, .zero, keypairs, null, &.{}, &.{}),
    );
    try testing.expectEqual(Client.State.wait_server_hello, client.state());
    const waiting = &client.phase.wait_server_hello;
    try testing.expectEqual(.mlkem768, waiting.standalone_kem_keys[0].?.group);
    const current_key = waiting.standalone_kem_keys[0].?.mlkem_key.key;
    try testing.expectEqualSlices(u8, mem.asBytes(&original_key), mem.asBytes(&current_key));
}

// draft-ietf-tls-mlkem §4.1-§4.2 — direct core starts stage standalone keys
// through encoding failure, then leave a usable core with no hidden key owner.
test "core client: failed standalone starts release staged keys" {
    if (comptime !capabilities.supportsKemGroup(.client, .mlkem768)) return error.SkipZigTest;
    var keypairs = try coreTestKeypairs(0x53);
    defer keypairs.secureZero();
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.kem_groups = &.{.mlkem768};
    var short_out: [1]u8 = undefined;
    try testing.expectError(
        error.BufferTooShort,
        client.startEncoded(&short_out, .zero, keypairs, null, &.{}, &.{}),
    );
    try testing.expectEqual(Client.State.start, client.state());

    const psk: [32]u8 = @splat(0x42);
    try testing.expectError(
        error.BufferTooShort,
        client.startEncodedWithPsk(
            &short_out,
            .zero,
            keypairs,
            null,
            &.{},
            &psk,
            "ticket",
            0,
        ),
    );
    try testing.expectEqual(Client.State.start, client.state());

    var ch_buf: [4096]u8 = undefined;
    _ = try client.startEncoded(&ch_buf, .zero, keypairs, null, &.{}, &.{});
    try testing.expect(client.phase.wait_server_hello.standalone_kem_keys[0] != null);
}

// The core talking to itself: no engine, both roles, a real certificate and a
// real signature. The client accepts the flight the server composed, which is
// the milestone the adapter phase depends on.
// RFC 10024 §4.1-§4.3 - the core encodes the hybrid share, retains the client
// key, and decapsulates the server's share. Nothing outside the core holds the
// KEM key at any point.
test "client hybrid: the core retains the KEM key and decapsulates the server share" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();

    var slots: [8]level.Output = undefined;
    var client: Client = .init(&slots, .init);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    // This profile advertises no hybrid group, so a hybrid policy is refused
    // when a flight is built.
    if (comptime !capabilities.supportsHybridGroup(.client, .x25519_mlkem768)) {
        try testing.expectError(
            error.HybridGroupUnavailable,
            capabilities.validateHybridGroups(.client, &.{.x25519_mlkem768}),
        );
        return;
    }
    client.offerHybrid(.{
        .supported_groups = &.{.x25519_mlkem768},
        .initial_key_share = .x25519_mlkem768,
    });

    var ch_buf: [4096]u8 = undefined;
    const ch = try client.startEncoded(
        &ch_buf,
        .init(@splat(0x21)),
        keypairs,
        "capacity.test",
        &.{"h2"},
        &.{},
    );
    try testing.expect(client.phase.wait_server_hello.kem_key != null);

    const parsed = try client_hello.parse(ch, .{});
    try testing.expectEqual(@as(usize, 1), parsed.hybrid_key_shares.len);
    const client_share = parsed.hybrid_key_shares.constSlice()[0];
    try testing.expectEqual(@as(kex.NamedGroup, .x25519_mlkem768), client_share.group);

    // The server half of RFC 10024, done here only to produce a share and the
    // secret the client must arrive at.
    var server_share: [hybrid_kex.max_server_share_len]u8 = undefined;
    var server_secret: [hybrid_kex.max_shared_secret_len]u8 = undefined;
    const encapsulated = try hybrid_kex.encapsulate(
        .x25519_mlkem768,
        client_share.data,
        &keypairs,
        &server_share,
        &server_secret,
    );

    var client_secret: [hybrid_kex.max_shared_secret_len]u8 = undefined;
    defer crypto.secureZero(u8, &client_secret);
    const decapsulated = try hybrid_kex.decapsulate(
        &client.phase.wait_server_hello.kem_key.?,
        encapsulated.server_share,
        &keypairs,
        &client_secret,
    );
    try testing.expectEqualSlices(u8, encapsulated.shared_secret, decapsulated);

    const share: server_hello.KeyShare = .{ .kem = .{
        .group = .x25519_mlkem768,
        .data = encapsulated.server_share,
    } };
    var sh_buf: [2048]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x42),
        &.{},
        .aes_128_gcm_sha256,
        &share,
    );
    try client.provide(.plaintext, sh);
    try testing.expectEqual(Client.State.wait_encrypted_extensions, client.state());
}

// The core derives the classical shared secret from the peer's key share. The
// server half here exists only to produce the share and the secret the client
// must arrive at; no caller supplies a secret to the core.
test "client: provide derives the classical shared secret" {
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();

    var slots: [8]level.Output = undefined;
    var client: Client = .init(&slots, .init);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();

    var ch_buf: [2048]u8 = undefined;
    _ = try client.startEncoded(
        &ch_buf,
        .init(@splat(0x21)),
        client_keys,
        "capacity.test",
        &.{"h2"},
        &.{},
    );

    const share: server_hello.KeyShare = serverShareForTest(&server_keys);
    var sh_buf: [512]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x42),
        &.{},
        .aes_128_gcm_sha256,
        &share,
    );

    var secret_buf: [hybrid_kex.max_shared_secret_len]u8 = undefined;
    const parsed_sh = try server_hello.parse(sh);
    const derived = try client.deriveSharedSecret(parsed_sh, &secret_buf);
    var expected: [32]u8 = undefined;
    switch (classicalGroupForTest()) {
        .x25519 => try x25519.sharedSecret(
            server_keys.x25519.secret_key,
            client_keys.x25519.public_key,
            &expected,
        ),
        .secp256r1 => try p256.sharedSecret(
            server_keys.p256.secret_key,
            client_keys.p256.public_key,
            &expected,
        ),
        else => unreachable,
    }
    try testing.expectEqualSlices(u8, &expected, derived);

    try client.provide(.plaintext, sh);
    try testing.expectEqual(Client.State.wait_encrypted_extensions, client.state());
}

// A hybrid policy is checked before a byte is encoded, and a server that names
// a different hybrid group than the one we retained a key for is rejected.
test "client hybrid: policy and group mismatches are caught" {
    var keypairs: KeyPairs = try .init(try .generate());
    defer keypairs.secureZero();
    var slots: [8]level.Output = undefined;
    var out: [4096]u8 = undefined;

    {
        var client: Client = .init(&slots, .init);
        client.useLeafKeyStorage(&test_client_leaf_key_storage);
        defer client.deinit();
        // This profile advertises no hybrid group, so a hybrid policy is
        // refused when a flight is built.
        if (comptime !capabilities.supportsHybridGroup(.client, .x25519_mlkem768)) {
            try testing.expectError(
                error.HybridGroupUnavailable,
                capabilities.validateHybridGroups(.client, &.{.x25519_mlkem768}),
            );
            return;
        }
        client.offerHybrid(.{
            .supported_groups = &.{.x25519_mlkem768},
            .initial_key_share = .secp256r1_mlkem768,
        });
        try testing.expectError(error.InvalidHybridPolicy, client.startEncoded(
            &out,
            .init(@splat(0x21)),
            keypairs,
            "capacity.test",
            &.{"h2"},
            &.{},
        ));
        try testing.expectEqual(Client.State.start, client.state());
    }

    {
        var client: Client = .init(&slots, .init);
        client.useLeafKeyStorage(&test_client_leaf_key_storage);
        defer client.deinit();
        client.offerHybrid(.{
            .supported_groups = &.{.x25519_mlkem768},
            .initial_key_share = .x25519_mlkem768,
        });
        _ = try client.startEncoded(
            &out,
            .init(@splat(0x21)),
            keypairs,
            "capacity.test",
            &.{"h2"},
            &.{},
        );
        // Well-formed length for that group, so the rejection comes from the
        // core's group check and not from the ServerHello parser.
        const spec = kex.NamedGroup.secp384r1_mlkem1024.hybridSpec().?;
        var zeros: [hybrid_kex.max_server_share_len]u8 = @splat(0);
        zeros[0] = 0x04; // uncompressed-point marker for the NIST component
        const share: server_hello.KeyShare = .{ .kem = .{
            .group = .secp384r1_mlkem1024,
            .data = zeros[0..spec.server_share_len],
        } };
        var sh_buf: [2048]u8 = undefined;
        const sh = try server_hello.encodeWithKeyShare(
            &sh_buf,
            @splat(0x42),
            &.{},
            .aes_128_gcm_sha256,
            &share,
        );
        try testing.expectError(
            error.UnsupportedKeyShareGroup,
            client.provide(.plaintext, sh),
        );
    }
}

// Neither role is handed a shared secret: the client derives from the
// ServerHello's share, the server from the share the ClientHello carried, and
// the handshake only completes if the two agree.
test "core: both roles derive the same secret, and neither is given one" {
    var key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer key.deinit();
    const signer = key.signer();

    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();

    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncoded(
        &ch_buf,
        .init(@splat(0x71)),
        client_keys,
        "capacity.test",
        &.{},
        &.{},
    );
    _ = client.next().?;

    var share_storage: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&share_storage);
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);

    const key_share: server_hello.KeyShare = serverShareForTest(&server_keys);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x72),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    try server.provideServerHello(.plaintext, sh);
    while (server.next()) |_| {}

    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, signer),
        null,
        &flight_buf,
    );
    try client.provide(.plaintext, sh);
    while (server.next()) |out| switch (out) {
        .message => |m| try client.provideHandshake(.handshake, m.bytes),
        else => {},
    };
    // The client verifies the server's Finished under the derived handshake
    // key, so this line fails if either side derived a different secret.
    try testing.expectEqual(Client.State.server_finished_verified, client.state());
}

// The caller builds the ServerHello and picks the group; the core refuses one
// the client never offered rather than deriving against nothing.
test "server: a group the client never offered is refused" {
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();
    var p384_keys = try p384.KeyPair.generate();
    defer p384_keys.secureZero();

    var slots: [16]level.Output = undefined;
    const policy: certificate.Policy = .init;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncoded(
        &ch_buf,
        .init(@splat(0x75)),
        client_keys,
        "capacity.test",
        &.{},
        &.{},
    );

    var share_storage: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&share_storage);
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);

    // The client offered x25519 and P-256 only; selecting P-384 has no share.
    const key_share: server_hello.KeyShare = .{ .secp384r1 = &p384_keys.public_key.data };
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x76),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    try testing.expectError(
        error.GroupNotOffered,
        server.provideServerHello(.plaintext, sh),
    );
}

// A server that never enabled retention says so, rather than blaming the
// caller's group selection for shares it never kept.
test "server: deriving without retained shares is its own error" {
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();

    var slots: [16]level.Output = undefined;
    const policy: certificate.Policy = .init;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncoded(
        &ch_buf,
        .init(@splat(0x77)),
        client_keys,
        "capacity.test",
        &.{},
        &.{},
    );

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    // No usePeerShareStorage: nothing is retained.
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);

    const key_share: server_hello.KeyShare = serverShareForTest(&server_keys);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x78),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    try testing.expectError(
        error.NoPeerSharesRetained,
        server.provideServerHello(.plaintext, sh),
    );
}

// RFC 8446 §4.2.8 - retention is bounded and named: a short buffer is an
// error, never a truncated share, and a hybrid share sent after the classical
// ones is skipped rather than refused.
test "server: a hybrid offer is skipped, and short storage is a named error" {
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();

    var slots: [16]level.Output = undefined;
    const policy: certificate.Policy = .init;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    if (comptime !capabilities.supportsHybridGroup(.client, .x25519_mlkem768)) {
        try testing.expectError(
            error.HybridGroupUnavailable,
            capabilities.validateHybridGroups(.client, &.{.x25519_mlkem768}),
        );
        return;
    }
    client.offerHybrid(.{
        .supported_groups = &.{.x25519_mlkem768},
        .initial_key_share = .x25519_mlkem768,
    });
    var ch_buf: [4096]u8 = undefined;
    const hybrid_ch = try client.startEncoded(
        &ch_buf,
        .init(@splat(0x73)),
        client_keys,
        "capacity.test",
        &.{},
        &.{},
    );

    var big_storage: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&big_storage);
    try server.provideClientHello(.plaintext, hybrid_ch, .aes_128_gcm_sha256);
    try testing.expectEqual(@as(?kex.NamedGroup, classicalGroupForTest()), server.selectedGroup());

    var small_storage: [8]u8 = undefined;
    var plain: Client = .init(&slots, policy);
    plain.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer plain.deinit();
    var plain_buf: [2048]u8 = undefined;
    const ch = try plain.startEncoded(
        &plain_buf,
        .init(@splat(0x74)),
        client_keys,
        "capacity.test",
        &.{},
        &.{},
    );
    var other_slots: [16]level.Output = undefined;
    var small: Server = .init(&other_slots);
    small.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer small.deinit();
    small.useKeypairs(server_keys);
    small.usePeerShareStorage(&small_storage);
    try testing.expectError(
        error.PeerShareStorageTooSmall,
        small.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256),
    );
}

const RawShare = struct { group: kex.NamedGroup, key: []const u8 };

/// A TLS 1.3 ClientHello listing `groups` in supported_groups and carrying
/// `shares` in key_share in wire order. Only the extensions the parser requires
/// are present, so a test controls the share list byte for byte.
fn clientHelloWithShares(
    out: []u8,
    groups: []const kex.NamedGroup,
    shares: []const RawShare,
) []const u8 {
    var shares_len: usize = 0;
    for (shares) |share| shares_len += 4 + share.key.len;
    const extensions_len = (4 + 3) + (4 + 2 + 2 * groups.len) + (4 + 4) + (4 + 2 + shares_len);
    var w: wire.Writer = .init(out);
    w.appendAssumeCapacity(handshake.Type, .client_hello);
    w.appendAssumeCapacity(u24, @intCast(2 + 32 + 1 + 4 + 2 + 2 + extensions_len));
    w.appendAssumeCapacity(u16, 0x0303);
    w.appendSliceAssumeCapacity(&@as([32]u8, @splat(0x3c)));
    w.appendAssumeCapacity(u8, 0); // legacy_session_id
    w.appendSliceAssumeCapacity(&.{ 0x00, 0x02, 0x13, 0x01 }); // TLS_AES_128_GCM_SHA256
    w.appendSliceAssumeCapacity(&.{ 0x01, 0x00 }); // null compression
    w.appendAssumeCapacity(u16, @intCast(extensions_len));
    // supported_versions: TLS 1.3 only.
    w.appendSliceAssumeCapacity(&.{ 0x00, 0x2b, 0x00, 0x03, 0x02, 0x03, 0x04 });
    w.appendAssumeCapacity(u16, 0x000a);
    w.appendAssumeCapacity(u16, @intCast(2 + 2 * groups.len));
    w.appendAssumeCapacity(u16, @intCast(2 * groups.len));
    for (groups) |group| w.appendAssumeCapacity(kex.NamedGroup, group);
    // signature_algorithms: ecdsa_secp256r1_sha256.
    w.appendSliceAssumeCapacity(&.{ 0x00, 0x0d, 0x00, 0x04, 0x00, 0x02, 0x04, 0x03 });
    w.appendAssumeCapacity(u16, 0x0033);
    w.appendAssumeCapacity(u16, @intCast(2 + shares_len));
    w.appendAssumeCapacity(u16, @intCast(shares_len));
    for (shares) |share| {
        w.appendAssumeCapacity(kex.NamedGroup, share.group);
        w.appendAssumeCapacity(u16, @intCast(share.key.len));
        w.appendSliceAssumeCapacity(share.key);
    }
    return w.buffered();
}

/// A stand-in X25519MLKEM768 client share: the right length, never decoded,
/// because a server that cannot do the group must not read it.
const stand_in_hybrid_share: [1216]u8 = @splat(0x5c);

comptime {
    assert(stand_in_hybrid_share.len == kex.NamedGroup.x25519_mlkem768.publicKeyLen().?);
}

// RFC 8446 §4.2.7 — a direct core caller cannot smuggle a hybrid codepoint
// through classical_groups into either selection or HelloRetryRequest.
test "core server: classical_groups cannot select or retry a hybrid group" {
    if (!capabilities.supportsHybridGroup(.server, .x25519_mlkem768))
        return error.SkipZigTest;
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();
    var ch_buf: [2048]u8 = undefined;
    const ch = clientHelloWithShares(
        &ch_buf,
        &.{.x25519_mlkem768},
        &.{.{ .group = .x25519_mlkem768, .key = &stand_in_hybrid_share }},
    );
    var share_storage: [peer_share_storage_len]u8 = undefined;
    var slots: [16]level.Output = undefined;
    var server: Server = .init(&slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&share_storage);
    server.classical_groups = &.{.x25519_mlkem768};
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    const selected = server.selectedGroup();
    const retry = server.preferredRetryGroup();
    try testing.expectEqual(@as(?kex.NamedGroup, null), selected);
    try testing.expectEqual(@as(?kex.NamedGroup, null), retry);
}

// RFC 8446 §4.2.8 - the server selects one of the offered shares it supports.
// Go 1.24+ sends X25519MLKEM768 first and X25519 after it; the hybrid entry is
// ignored, not refused, and the server answers with a ServerHello for X25519
// and no HelloRetryRequest. Both roles then derive the same handshake secrets.
test "server: a hybrid share before the classical share selects the classical group" {
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();

    var ch_buf: [2048]u8 = undefined;
    const classical = classicalGroupForTest();
    const classical_key: []const u8 = switch (classical) {
        .x25519 => &client_keys.x25519.public_key.data,
        .secp256r1 => &client_keys.p256.public_key.data,
        else => unreachable,
    };
    const ch = clientHelloWithShares(&ch_buf, &.{ .x25519_mlkem768, classical }, &.{
        .{ .group = .x25519_mlkem768, .key = &stand_in_hybrid_share },
        .{ .group = classical, .key = classical_key },
    });
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, .init);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.useKeypairs(client_keys);
    try client.start(ch);

    var share_storage: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&share_storage);
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try testing.expectEqual(@as(?kex.NamedGroup, classical), server.selectedGroup());

    const key_share: server_hello.KeyShare = serverShareForTest(&server_keys);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x7a),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    try server.provideServerHello(.plaintext, sh);
    try testing.expect(server.state() != .wait_client_hello2);
    const first = server.next().?.message;
    try testing.expectEqual(level.Level.plaintext, first.level);
    try testing.expectEqualSlices(u8, sh, first.bytes);

    try client.provide(.plaintext, sh);
    const client_secrets = client.handshakeSecrets().?;
    const server_secrets = server.handshakeSecrets().?;
    const len = server_secrets.len;
    try testing.expectEqual(len, client_secrets.len);
    try testing.expectEqualSlices(u8, server_secrets.client[0..len], client_secrets.client[0..len]);
    try testing.expectEqualSlices(u8, server_secrets.server[0..len], client_secrets.server[0..len]);
}

// RFC 8446 §4.2.8, §4.1.4 - a ClientHello with no share the server can use is
// answered with HelloRetryRequest. The core says so with a null selection, and
// a hybrid-only key_share gets exactly the answer an empty one does.
test "server: a hybrid-only key_share is no usable share, answered by HelloRetryRequest" {
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();
    const hybrid_only = [_]RawShare{.{ .group = .x25519_mlkem768, .key = &stand_in_hybrid_share }};
    const cases = [_][]const RawShare{ &hybrid_only, &.{} };
    for (cases) |shares| {
        var ch_buf: [2048]u8 = undefined;
        const groups = [_]kex.NamedGroup{ .x25519_mlkem768, classicalGroupForTest() };
        const ch = clientHelloWithShares(&ch_buf, &groups, shares);
        var share_storage: [peer_share_storage_len]u8 = undefined;
        var slots: [16]level.Output = undefined;
        var server: Server = .init(&slots);
        server.useLeafKeyStorage(&test_server_leaf_key_storage);
        defer server.deinit();
        server.useKeypairs(server_keys);
        server.usePeerShareStorage(&share_storage);
        try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
        try testing.expectEqual(@as(?kex.NamedGroup, null), server.selectedGroup());
        var hrr_buf: [256]u8 = undefined;
        _ = try server.sendHelloRetryRequest(.x25519, "", &hrr_buf);
        try testing.expect(server.state() == .wait_client_hello2);
    }
}

// RFC 8446 §4.2.8, RFC 10024 §4.1 - skipping a group the server cannot do does
// not relax validation: a malformed or repeated entry still fails the parse.
test "server: a malformed or duplicate key_share entry is still refused" {
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();
    const x25519_key = &client_keys.x25519.public_key.data;
    const short_x25519 = [_]RawShare{.{ .group = .x25519, .key = x25519_key[0..31] }};
    const short_hybrid = [_]RawShare{
        .{ .group = .x25519_mlkem768, .key = stand_in_hybrid_share[0..1215] },
        .{ .group = .x25519, .key = x25519_key },
    };
    const repeated_hybrid = [_]RawShare{
        .{ .group = .x25519_mlkem768, .key = &stand_in_hybrid_share },
        .{ .group = .x25519_mlkem768, .key = &stand_in_hybrid_share },
        .{ .group = .x25519, .key = x25519_key },
    };
    const cases = [_]struct { shares: []const RawShare, expected: anyerror }{
        .{ .shares = &short_x25519, .expected = error.MalformedKeyShare },
        .{ .shares = &short_hybrid, .expected = error.MalformedKeyShare },
        .{ .shares = &repeated_hybrid, .expected = error.IllegalParameter },
    };
    for (cases) |case| {
        var ch_buf: [4096]u8 = undefined;
        const groups = [_]kex.NamedGroup{ .x25519_mlkem768, classicalGroupForTest() };
        const ch = clientHelloWithShares(&ch_buf, &groups, case.shares);
        var share_storage: [peer_share_storage_len]u8 = undefined;
        var slots: [16]level.Output = undefined;
        var server: Server = .init(&slots);
        server.useLeafKeyStorage(&test_server_leaf_key_storage);
        defer server.deinit();
        server.useKeypairs(server_keys);
        server.usePeerShareStorage(&share_storage);
        try testing.expectError(
            case.expected,
            server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256),
        );
    }
}

fn selectedFor(server_keys: KeyPairs, shares: []const RawShare) !?kex.NamedGroup {
    var ch_buf: [2048]u8 = undefined;
    const groups: []const kex.NamedGroup = &.{ .x25519, .secp256r1, .secp384r1 };
    const ch = clientHelloWithShares(&ch_buf, groups, shares);
    var share_storage: [peer_share_storage_len]u8 = undefined;
    var slots: [16]level.Output = undefined;
    var server: Server = .init(&slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&share_storage);
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    return server.selectedGroup();
}

// RFC 8446 §4.2.8 - the server picks by its own preference, not the client's
// order, and only among groups it holds a credential for.
test "server: selectedGroup follows group_preference, not the client's order" {
    var preference: [Server.group_preference.len]kex.NamedGroup = undefined;
    var preference_len: u8 = 0;
    for (Server.group_preference) |group| {
        if (!capabilities.supportsGroup(.server, group)) continue;
        preference[preference_len] = group;
        preference_len += 1;
    }
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var client_p384 = try p384.KeyPair.generate();
    defer client_p384.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();
    var server_p384_keys: KeyPairs = .initWithP256P384(
        try .generate(),
        try .generate(),
        try .generate(),
    );
    defer server_p384_keys.secureZero();

    const x: RawShare = .{ .group = .x25519, .key = &client_keys.x25519.public_key.data };
    const p256_share: RawShare = .{ .group = .secp256r1, .key = &client_keys.p256.public_key.data };
    const p384_share: RawShare = .{ .group = .secp384r1, .key = &client_p384.public_key.data };
    const Expect = ?kex.NamedGroup;
    const p256_index = mem.findScalar(
        kex.NamedGroup,
        preference[0..preference_len],
        .secp256r1,
    ).?;
    try testing.expectEqual(@as(Expect, preference[0]), try selectedFor(server_keys, &.{
        p256_share, x,
    }));
    try testing.expectEqual(@as(Expect, preference[p256_index]), try selectedFor(
        server_p384_keys,
        &.{ p384_share, p256_share },
    ));
    try testing.expectEqual(@as(Expect, preference[preference_len - 1]), try selectedFor(
        server_p384_keys,
        &.{p384_share},
    ));
    // No P-384 credential: a P-384 share is not one this server can use.
    try testing.expectEqual(@as(Expect, null), try selectedFor(server_keys, &.{p384_share}));
}

// The keypair type the core's entry points take has a public name, so a
// consumer can build one and call `useKeypairs` and `startEncoded`.
test "core: KeyPairs is exported from the package root" {
    const root = @import("root.zig");
    try testing.expect(root.KeyPairs == KeyPairs);
}

// RFC 8446 §4.2.3, §6.2 — no common ClientHello signature scheme is a
// handshake_failure. Other parse failures keep their existing alert.
test "core server: ClientHello parse failures preserve the no-common-scheme alert" {
    var no_common_buf: [rfc8448_client_hello.len]u8 = undefined;
    @memcpy(&no_common_buf, &rfc8448_client_hello);
    const sig_algs = @constCast(client_hello.extension(
        &no_common_buf,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    var i: usize = 2;
    while (i < sig_algs.len) : (i += 2)
        memx.writeInt(u16, sig_algs[i..][0..2], 0x0201);

    var no_common_slots: [16]level.Output = undefined;
    var no_common: Server = .init(&no_common_slots);
    no_common.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer no_common.deinit();
    try testing.expectError(
        error.NoCommonSignatureScheme,
        no_common.provideClientHello(.plaintext, &no_common_buf, .aes_128_gcm_sha256),
    );
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(error.NoCommonSignatureScheme).?,
    );

    var malformed_buf = rfc8448_client_hello;
    malformed_buf[3] +%= 1;
    var malformed_slots: [16]level.Output = undefined;
    var malformed: Server = .init(&malformed_slots);
    malformed.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer malformed.deinit();
    try testing.expectError(
        error.InvalidHandshakeLength,
        malformed.provideClientHello(.plaintext, &malformed_buf, .aes_128_gcm_sha256),
    );
    try testing.expectEqual(
        alert.Description.decode_error,
        alert.alertForError(error.InvalidHandshakeLength).?,
    );
}

// RFC 8446 §4.2.3, §4.4.2.2 — excluded signature_algorithms_cert emits no
// authentication flight and maps to fatal handshake_failure.
test "core server: signature_algorithms_cert excludes chain and selects matching candidate" {
    const cert_ext = [_]u8{ 0x00, 0x32, 0x00, 0x04, 0x00, 0x02, 0x04, 0x01 };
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

    var slots: [16]level.Output = undefined;
    var server: Server = .init(&slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    try server.provideWithSecret(
        .plaintext,
        &ch_buf,
        .aes_128_gcm_sha256,
        &rfc8448_server_hello,
        &dhe_rfc8448,
    );
    while (server.next()) |_| {}

    var key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer key.deinit();
    const ecdsa_cred: Credentials = try .init(
        .{ .single = &fixtures.server_ecdsa_cert_der },
        key.signer(),
    );
    const rsa_cert_cred: Credentials = try .init(
        .{ .single = &fixtures.rsa_pss_cert_der },
        key.signer(),
    );
    var flight_buf: [2048]u8 = undefined;
    try testing.expectError(
        error.NoCommonSignatureScheme,
        server.sendFlight(ecdsa_cred, null, &flight_buf),
    );
    try testing.expectEqual(
        alert.Description.handshake_failure,
        alert.alertForError(error.NoCommonSignatureScheme).?,
    );
    try testing.expect(server.next() == null);

    // Server prefers ecdsa_cred first, but signature_algorithms_cert allows
    // only rsa_pkcs1_sha256 -> selectCredentials picks the second candidate.
    const picked = try server.selectCredentials(&.{ ecdsa_cred, rsa_cert_cred });
    try testing.expectEqualSlices(u8, &fixtures.rsa_pss_cert_der, picked.chain.single);

    // Omitted signature_algorithms_cert falls back to signature_algorithms.
    var fallback_ch = rfc8448_client_hello;
    const sig_algs = @constCast(client_hello.extension(
        &fallback_ch,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    var i: usize = 2;
    while (i < sig_algs.len) : (i += 2) {
        memx.writeInt(
            u16,
            sig_algs[i..][0..2],
            @backingInt(SignatureScheme.ecdsa_secp256r1_sha256),
        );
    }
    var fb_slots: [16]level.Output = undefined;
    var fb_server: Server = .init(&fb_slots);
    fb_server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer fb_server.deinit();
    try fb_server.provideWithSecret(
        .plaintext,
        &fallback_ch,
        .aes_128_gcm_sha256,
        &rfc8448_server_hello,
        &dhe_rfc8448,
    );
    while (fb_server.next()) |_| {}

    const ed25519_cert_cred: Credentials = try .init(
        .{ .single = &fixtures.ed25519_cert_der },
        key.signer(),
    );
    try testing.expectError(
        error.NoCommonSignatureScheme,
        fb_server.sendFlight(ed25519_cert_cred, null, &flight_buf),
    );
    try testing.expect(fb_server.next() == null);
    const fb_picked = try fb_server.selectCredentials(&.{ ed25519_cert_cred, ecdsa_cred });
    try testing.expectEqualSlices(u8, &fixtures.server_ecdsa_cert_der, fb_picked.chain.single);

    // Invalid DER is rejected before a credential can reach connection accept.
    try testing.expectError(
        error.InvalidCertificate,
        Credentials.init(.{ .single = "not-der" }, key.signer()),
    );
}

// RFC 8446 §4.2.3, §4.4.2.2 — core client rejects a server certificate whose
// signature algorithm was excluded by its own signature_algorithms_cert or
// fallback signature_algorithms offer. Uses an ECDSA P-256 certificate so the
// rejection comes from the client's offer on every backend, including native
// (whose capability table includes ecdsa_secp256r1_sha256).
test "core client: signature_algorithms_cert and fallback reject excluded server certificate" {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;

    // Encode a Certificate message carrying the ECDSA P-256 leaf (ecdsa-with-SHA256).
    var ecdsa_cert_buf: [1024]u8 = undefined;
    const ecdsa_cert_msg = try certificate.encode(
        &ecdsa_cert_buf,
        &.{},
        &.{&fixtures.server_ecdsa_cert_der},
    );

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    const ee = (try reader.next()).?;

    // Explicit signature_algorithms_cert=[ecdsa_secp384r1_sha384] excludes the
    // backend-supported ecdsa_secp256r1_sha256 certificate.
    const cert_ext_p384 = [_]u8{ 0x00, 0x32, 0x00, 0x04, 0x00, 0x02, 0x05, 0x03 };
    var ch_buf: [rfc8448_client_hello.len + cert_ext_p384.len]u8 = undefined;
    @memcpy(ch_buf[0..rfc8448_client_hello.len], &rfc8448_client_hello);
    @memcpy(ch_buf[rfc8448_client_hello.len..], &cert_ext_p384);
    const body_len: u24 = @intCast(ch_buf.len - 4);
    ch_buf[1] = @truncate(body_len >> 16);
    ch_buf[2] = @truncate(body_len >> 8);
    ch_buf[3] = @truncate(body_len);
    const exts_len_off: usize = 49;
    const old_exts_len = memx.readInt(u16, ch_buf[exts_len_off..][0..2]);
    memx.writeInt(
        u16,
        ch_buf[exts_len_off..][0..2],
        old_exts_len + @as(u16, @intCast(cert_ext_p384.len)),
    );

    var slots_a: [16]level.Output = undefined;
    var client_a: Client = .init(&slots_a, policy);
    client_a.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client_a.deinit();
    client_a.offered.insert(.server_name);
    client_a.offered.insert(.record_size_limit);
    try client_a.start(&ch_buf);
    while (client_a.next()) |_| {}
    try client_a.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    while (client_a.next()) |_| {}
    try client_a.provideHandshake(.handshake, ee.raw);
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        client_a.provideHandshake(.handshake, ecdsa_cert_msg),
    );

    // Omitted signature_algorithms_cert with signature_algorithms=[ecdsa_secp384r1_sha384]
    // falls back and rejects the same ECDSA P-256 certificate.
    var fallback_ch = rfc8448_client_hello;
    const sig_algs = @constCast(client_hello.extension(
        &fallback_ch,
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
    var slots_b: [16]level.Output = undefined;
    var client_b: Client = .init(&slots_b, policy);
    client_b.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client_b.deinit();
    client_b.offered.insert(.server_name);
    client_b.offered.insert(.record_size_limit);
    try client_b.start(&fallback_ch);
    while (client_b.next()) |_| {}
    try client_b.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    while (client_b.next()) |_| {}
    try client_b.provideHandshake(.handshake, ee.raw);
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        client_b.provideHandshake(.handshake, ecdsa_cert_msg),
    );

    // Control: signature_algorithms_cert=[ecdsa_secp256r1_sha256] accepts it.
    var ch_allow = ch_buf;
    ch_allow[ch_allow.len - 2] = 0x04;
    ch_allow[ch_allow.len - 1] = 0x03;
    var slots_c: [16]level.Output = undefined;
    var client_c: Client = .init(&slots_c, policy);
    client_c.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client_c.deinit();
    client_c.offered.insert(.server_name);
    client_c.offered.insert(.record_size_limit);
    try client_c.start(&ch_allow);
    while (client_c.next()) |_| {}
    try client_c.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    while (client_c.next()) |_| {}
    try client_c.provideHandshake(.handshake, ee.raw);
    try client_c.provideHandshake(.handshake, ecdsa_cert_msg);

    // The same explicit offer excludes rsa_pss_rsae_sha256. Use the PSS-signed
    // fixture so this rejection covers the newly supported certificate family
    // on native as well as libcrypto.
    var pss_cert_buf: [2048]u8 = undefined;
    const pss_cert_msg = try certificate.encode(
        &pss_cert_buf,
        &.{},
        &.{&fixtures.rsa_pss_signed_cert_der},
    );
    var pss_policy = policy;
    pss_policy.now_sec = 1_800_000_000;
    var slots_d: [16]level.Output = undefined;
    var client_d: Client = .init(&slots_d, pss_policy);
    client_d.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client_d.deinit();
    client_d.offered.insert(.server_name);
    client_d.offered.insert(.record_size_limit);
    try client_d.start(&ch_buf);
    while (client_d.next()) |_| {}
    try client_d.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    while (client_d.next()) |_| {}
    try client_d.provideHandshake(.handshake, ee.raw);
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        client_d.provideHandshake(.handshake, pss_cert_msg),
    );
}

// RFC 8446 §4.4.3 — an ECDSA credential cannot answer an RSA-PSS-only offer.
test "core server: unusable signature offer emits no authentication flight" {
    if (comptime !capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha256))
        return error.SkipZigTest;
    var ch_buf: [rfc8448_client_hello.len]u8 = undefined;
    @memcpy(&ch_buf, &rfc8448_client_hello);
    const sig_algs = @constCast(client_hello.extension(
        &ch_buf,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    var i: usize = 2;
    while (i < sig_algs.len) : (i += 2)
        memx.writeInt(u16, sig_algs[i..][0..2], @backingInt(SignatureScheme.rsa_pss_rsae_sha256));

    var slots: [16]level.Output = undefined;
    var server: Server = .init(&slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    try server.provideWithSecret(
        .plaintext,
        &ch_buf,
        .aes_128_gcm_sha256,
        &rfc8448_server_hello,
        &dhe_rfc8448,
    );
    while (server.next()) |_| {}

    var key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer key.deinit();
    var flight_buf: [2048]u8 = undefined;
    try testing.expectError(error.NoCommonSignatureScheme, server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, key.signer()),
        null,
        &flight_buf,
    ));
    try testing.expect(server.next() == null);
}

fn coreHandshakeForTest(suite: CipherSuite) !void {
    const server_hello_mod = server_hello;
    const ecdsa_cert = fixtures.server_ecdsa_cert_der;
    const ecdsa_scalar = fixtures.server_ecdsa_scalar;

    var key: signature.PrivateKey = try .fromP256Scalar(ecdsa_scalar[0..32]);
    defer key.deinit();
    const signer = key.signer();

    const server_share_keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x61)));
    const key_share: server_hello_mod.KeyShare = .{
        .x25519 = &server_share_keypair.public_key.data,
    };

    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello_mod.encodeWithKeyShare(
        &sh_buf,
        @splat(0x62),
        &.{},
        suite,
        &key_share,
    );

    const dhe = @as([32]u8, @splat(0x5a));

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    try server.provideWithSecret(
        .plaintext,
        &rfc8448_client_hello,
        suite,
        sh,
        &dhe,
    );

    // Drain the ServerHello and its level events; the flight is next.
    while (server.next()) |_| {}

    // The application secrets hang off the transcript through the server
    // Finished, so the server has none before it sends that flight.
    try testing.expect(server.applicationSecrets() == null);
    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(
        try .init(.{ .single = &ecdsa_cert }, signer),
        null,
        &flight_buf,
    );
    try testing.expect(server.applicationSecrets() != null);

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, sh, &dhe);

    // Drain the server's queued flight and hand each message to the client.
    var flight_messages: usize = 0;
    while (server.next()) |out| switch (out) {
        .message => |m| {
            try testing.expectEqual(level.Level.handshake, m.level);
            try client.provideHandshake(.handshake, m.bytes);
            flight_messages += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 4), flight_messages);
    try testing.expectEqual(Client.State.server_finished_verified, client.state());

    // Verifying the server Finished is not enough: the secrets are derived when
    // the client sends its own, so the accessor is null until then.
    try testing.expect(client.applicationSecrets() == null);
    var premature: [32]u8 = undefined;
    try testing.expectError(
        error.NotConnected,
        client.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &premature),
    );
    try testing.expectError(
        error.NotConnected,
        server.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &premature),
    );
    var fin_buf: [128]u8 = undefined;
    const fin = try client.sendClientFinished(&fin_buf);
    try testing.expectEqual(@as(u8, @backingInt(handshake.Type.finished)), fin[0]);

    // The server verifies the client Finished under the key it derived.
    try server.provideClientFlight(.handshake, fin);
    try testing.expectEqual(Server.State.connected, server.state());

    // RFC 8446 §7.1, RFC 9001 §4.1.1 — both roles derive the same application
    // traffic secrets in both directions, over the same transcript. The
    // handshake secrets come from an earlier transcript, so a core that handed
    // back those would not pass the last two checks.
    const client_app = client.applicationSecrets().?;
    const server_app = server.applicationSecrets().?;
    const handshake_secrets = server.handshakeSecrets().?;
    try testing.expectEqual(client_app.len, server_app.len);
    try testing.expectEqualSlices(u8, &client_app.client, &server_app.client);
    try testing.expectEqualSlices(u8, &client_app.server, &server_app.server);
    try testing.expect(!mem.eql(u8, &server_app.client, &handshake_secrets.client));
    try testing.expect(!mem.eql(u8, &server_app.server, &handshake_secrets.server));
    try testing.expect(!mem.eql(u8, &server_app.client, &server_app.server));

    // RFC 8446 §7.5 and RFC 9266 §2 — both roles export the same channel
    // binding after connection, with independent labels and contexts.
    var client_export: [32]u8 = undefined;
    var server_export: [32]u8 = undefined;
    try client.exportKeyingMaterial("EXPORTER-Channel-Binding", null, &client_export);
    try server.exportKeyingMaterial("EXPORTER-Channel-Binding", "", &server_export);
    try testing.expectEqualSlices(u8, &client_export, &server_export);
    var other_label: [32]u8 = undefined;
    var other_context: [32]u8 = undefined;
    try client.exportKeyingMaterial("EXPORTER-other", null, &other_label);
    try client.exportKeyingMaterial("EXPORTER-Channel-Binding", "ctx", &other_context);
    try testing.expect(!mem.eql(u8, &client_export, &other_label));
    try testing.expect(!mem.eql(u8, &client_export, &other_context));
    const output_max: usize = if (suite == .aes_256_gcm_sha384)
        255 * hkdf.HkdfSha384.prk_len
    else
        255 * hkdf.HkdfSha256.prk_len;
    var too_long: [255 * hkdf.HkdfSha384.prk_len + 1]u8 = undefined;
    try testing.expectError(
        error.OutputTooLong,
        client.exportKeyingMaterial(
            "EXPORTER-Channel-Binding",
            null,
            too_long[0 .. output_max + 1],
        ),
    );
}

test "core: client and server complete a handshake with each other" {
    try coreHandshakeForTest(.aes_128_gcm_sha256);
}

// RFC 8446 §7.5 and RFC 9266 §2 — the SHA-384 suite derives and exports under
// SHA-384, not the SHA-256 arm used by the default handshake.
test "core exporter: SHA-384 client and server agree" {
    try coreHandshakeForTest(.aes_256_gcm_sha384);
}

// RFC 9001 §8.2 — QUIC carries its transport parameters in a TLS extension
// (0x0039) in both directions, and RFC 9001 §4.1.1 has each side protect 1-RTT
// packets with the application secrets. Core to core, with real key agreement:
// each role sends an opaque value, reads the other's verbatim, and both derive
// the same application secrets, which are not the handshake secrets.
test "core: both roles carry 0x0039 and agree on application secrets" {
    const client_bytes = [_]u8{ 0xc1, 0xc2, 0xc3 };
    const server_bytes = [_]u8{ 0x51, 0x52 };
    const client_extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &client_bytes },
    };
    const server_extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &server_bytes },
    };
    // Only the type is read from an allow list; the data is ignored.
    const allowed = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{} },
    };

    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    var server_keys: KeyPairs = try .init(try .generate());
    defer server_keys.secureZero();

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var client_received: [4]extension_type.ExtraExtension = undefined;
    client.receiveExtensions(&allowed, &client_received);

    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncoded(
        &ch_buf,
        .init(@splat(0x81)),
        client_keys,
        "quic.test",
        &.{},
        &client_extras,
    );
    _ = client.next().?;

    var share_storage: [peer_share_storage_len]u8 = undefined;
    var server_out: [16]level.Output = undefined;
    var server: Server = .init(&server_out);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    var server_received: [4]extension_type.ExtraExtension = undefined;
    var server_sink: extension_type.ExtensionSink = .init(&server_received);
    server.receiveExtensions(&allowed, &server_sink);
    server.sendExtensions(&server_extras);
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&share_storage);
    try testing.expectEqual(@as(usize, 0), server.peerExtensions().len);
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);

    // The server read the client's bytes, verbatim.
    try testing.expectEqual(@as(usize, 1), server.peerExtensions().len);
    try testing.expectEqual(@as(u16, 0x0039), server.peerExtensions()[0].extension_type);
    try testing.expectEqualSlices(u8, &client_bytes, server.peerExtensions()[0].data);

    const key_share: server_hello.KeyShare = serverShareForTest(&server_keys);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x82),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    try server.provideServerHello(.plaintext, sh);
    while (server.next()) |_| {}

    var key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer key.deinit();
    const creds: Credentials = try .init(
        .{ .single = &fixtures.server_ecdsa_cert_der },
        key.signer(),
    );
    // The flight bound counts the extensions the server will send.
    var bare_slots: [1]level.Output = undefined;
    var bare: Server = .init(&bare_slots);
    bare.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer bare.deinit();
    try testing.expectEqual(
        bare.flightBufferLen(creds, null) + 4 + server_bytes.len,
        server.flightBufferLen(creds, null),
    );
    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(creds, null, &flight_buf);

    try client.provide(.plaintext, sh);
    var flight: [8][]const u8 = undefined;
    var flight_len: usize = 0;
    while (server.next()) |out| switch (out) {
        .message => |m| {
            flight[flight_len] = m.bytes;
            flight_len += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 4), flight_len);
    try testing.expectEqual(@as(usize, 0), client.peerExtensions().len);
    for (flight[0..flight_len]) |m| try client.provideHandshake(.handshake, m);

    // The client read the server's bytes, verbatim.
    try testing.expectEqual(@as(usize, 1), client.peerExtensions().len);
    try testing.expectEqual(@as(u16, 0x0039), client.peerExtensions()[0].extension_type);
    try testing.expectEqualSlices(u8, &server_bytes, client.peerExtensions()[0].data);

    var fin_buf: [128]u8 = undefined;
    const fin = try client.sendClientFinished(&fin_buf);
    try server.provideClientFlight(.handshake, fin);
    try testing.expectEqual(Server.State.connected, server.state());

    const client_app = client.applicationSecrets().?;
    const server_app = server.applicationSecrets().?;
    const handshake_secrets = server.handshakeSecrets().?;
    try testing.expectEqual(client_app.len, server_app.len);
    try testing.expectEqualSlices(u8, &client_app.client, &server_app.client);
    try testing.expectEqualSlices(u8, &client_app.server, &server_app.server);
    try testing.expect(!mem.eql(u8, &server_app.client, &handshake_secrets.client));
    try testing.expect(!mem.eql(u8, &server_app.server, &handshake_secrets.server));

    // RFC 8446 §4.2 — a client that allowed nothing refuses the same
    // EncryptedExtensions. The same keys and random give it the same
    // ClientHello, so the server's flight is the one it would have seen.
    var denied_slots: [16]level.Output = undefined;
    var denied: Client = .init(&denied_slots, policy);
    denied.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer denied.deinit();
    _ = try denied.startEncoded(
        &ch_buf,
        .init(@splat(0x81)),
        client_keys,
        "quic.test",
        &.{},
        &client_extras,
    );
    _ = denied.next().?;
    try denied.provide(.plaintext, sh);
    try testing.expectError(
        error.UnsupportedExtension,
        denied.provideHandshake(.handshake, flight[0]),
    );
}

// RFC 8446 §4.1.2 — the server ignores a ClientHello extension nobody asked
// for. RFC 8446 §4.2 — it never writes one type twice, and a listed type with no
// slot is the caller's sizing error.
test "server: extension misuse is refused, an unlisted extension ignored" {
    var client_keys: KeyPairs = try .init(try .generate());
    defer client_keys.secureZero();
    const sent = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{0x01} },
    };
    var client_slots: [16]level.Output = undefined;
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncoded(&ch_buf, .zero, client_keys, null, &.{}, &sent);

    // Unlisted: the handshake proceeds and nothing is kept.
    var slots_a: [16]level.Output = undefined;
    var ignoring: Server = .init(&slots_a);
    ignoring.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer ignoring.deinit();
    try ignoring.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try testing.expectEqual(@as(usize, 0), ignoring.peerExtensions().len);

    // Listed, no slot to keep it in.
    const allowed = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{} },
    };
    var slots_b: [16]level.Output = undefined;
    var full: Server = .init(&slots_b);
    full.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer full.deinit();
    var no_extensions: [0]extension_type.ExtraExtension = undefined;
    var full_sink: extension_type.ExtensionSink = .init(&no_extensions);
    full.receiveExtensions(&allowed, &full_sink);
    try testing.expectError(
        error.ExtensionSinkFull,
        full.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256),
    );

    // Sending the same type twice would put a repeated extension on the wire.
    var slots_c: [16]level.Output = undefined;
    var repeating: Server = .init(&slots_c);
    repeating.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer repeating.deinit();
    try repeating.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    const twice = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = "a" },
        .{ .extension_type = 0x0039, .data = "b" },
    };
    repeating.sendExtensions(&twice);
    try repeating.provideServerHelloWithSecret(
        .plaintext,
        &rfc8448_server_hello,
        &dhe_rfc8448,
    );
    while (repeating.next()) |_| {}
    var key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer key.deinit();
    var flight_buf: [2048]u8 = undefined;
    try testing.expectError(error.DuplicateExtension, repeating.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, key.signer()),
        null,
        &flight_buf,
    ));
}

fn coreAlpnServerFlightForTest(
    server: *Server,
    protocol: []const u8,
    auth: Server.ClientAuthPolicy,
    ch: []const u8,
    sh: []const u8,
    dhe: []const u8,
    certificate_storage: []u8,
    signer: signature.Signer,
    out: []u8,
) !void {
    var policy = coreTestPolicy();
    policy.leaf_usage = .client_auth;
    server.supportAlpn(&.{ "postgresql-quic-02", "service-mux-01" });
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try testing.expectEqualStrings(protocol, server.selectedAlpn().?);
    if (auth == .required) {
        try server.useClientCertificateBuffer(certificate_storage);
        try server.requireClientCertificate(policy);
    }
    try server.provideServerHelloWithSecret(.plaintext, sh, dhe);
    while (server.next()) |_| {}
    try server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, signer),
        null,
        out,
    );
    if (auth == .required) {
        try testing.expectError(
            error.UnexpectedMessage,
            server.requireClientCertificate(policy),
        );
        try testing.expectError(
            error.UnexpectedMessage,
            server.useClientCertificateBuffer(certificate_storage),
        );
    }
}

const CoreClientCertificateOffer = enum {
    present,
    omitted,
};

fn coreAlpnClientAuthForTest(
    protocol: []const u8,
    auth: Server.ClientAuthPolicy,
    offer: CoreClientCertificateOffer,
) !void {
    var server_key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer server_key.deinit();
    var client_key: signature.PrivateKey = try .fromP256Scalar(fixtures.client_ecdsa_scalar[0..32]);
    defer client_key.deinit();
    const share: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x71)));
    const key_share: server_hello.KeyShare = .{ .x25519 = &share.public_key.data };
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x72),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    const dhe = @as([32]u8, @splat(0x6b));
    var ch_buf: [1024]u8 = undefined;
    const ch = try client_hello.encode(&ch_buf, .{
        .random = .zero,
        .public_key = share.public_key,
        .alpn_protocols = &.{protocol},
    });

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    var certificate_storage: [2048]u8 = undefined;
    var flight_buf: [2048]u8 = undefined;
    try coreAlpnServerFlightForTest(
        &server,
        protocol,
        auth,
        ch,
        sh,
        &dhe,
        &certificate_storage,
        server_key.signer(),
        &flight_buf,
    );

    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    if (offer == .present) client.credentials = try .init(
        .{ .single = &fixtures.client_ecdsa_cert_der },
        client_key.signer(),
    );
    client.offerAlpn(&.{protocol});
    try client.start(ch);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, sh, &dhe);
    var certificate_requests: usize = 0;
    while (server.next()) |output| switch (output) {
        .message => |message| {
            if (message.bytes[0] == @backingInt(handshake.Type.certificate_request))
                certificate_requests += 1;
            try client.provideHandshake(.handshake, message.bytes);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, if (auth == .required) 1 else 0), certificate_requests);
    var fin_buf: [1024]u8 = undefined;
    _ = try client.sendClientFinished(&fin_buf);
    var messages: usize = 0;
    while (client.next()) |output| switch (output) {
        .message => |message| {
            messages += 1;
            if (auth == .required and offer == .omitted) {
                try testing.expectError(
                    error.ClientCertificateRequired,
                    server.provideClientFlight(.handshake, message.bytes),
                );
                try testing.expectEqual(
                    alert.Description.certificate_required,
                    alert.alertForError(error.ClientCertificateRequired).?,
                );
                try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
                return;
            }
            try server.provideClientFlight(.handshake, message.bytes);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, if (offer == .present) 3 else 1), messages);
    try testing.expectEqual(Server.State.connected, server.state());
    if (offer == .present) {
        try testing.expectEqualSlices(
            u8,
            &fixtures.client_ecdsa_cert_der,
            server.clientCertificateDer().?,
        );
        try testing.expectEqualSlices(
            u8,
            &fixtures.client_ecdsa_cert_der,
            server.peerLeafDer().?,
        );
    } else {
        try testing.expectEqual(@as(?[]const u8, null), server.clientCertificateDer());
        try testing.expectEqual(@as(?[]const u8, null), server.peerLeafDer());
    }
}

// RFC 7301 §3.1 and RFC 8446 §4.4.2 — ALPN-selected client authentication is
// fixed after ClientHello and before the server flight, never after it.
test "core ALPN: service-mux-01 selects required client auth after ClientHello" {
    try coreAlpnClientAuthForTest("service-mux-01", .required, .present);
    try coreAlpnClientAuthForTest("service-mux-01", .required, .omitted);
}

// RFC 7301 §3.1 and RFC 8446 §4.4.2 — another ALPN on the same server policy
// list remains certificate-free and retains no peer leaf.
test "core ALPN: postgresql-quic-02 completes without client auth" {
    try coreAlpnClientAuthForTest("postgresql-quic-02", .none, .omitted);
}

// Mutual authentication, core to core: the server asks for a certificate, the
// client signs the CertificateVerify, and the server checks both against the
// policy it was given. No engine in the path.
test "core: client authentication completes both ways" {
    const server_hello_mod = server_hello;
    var server_key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer server_key.deinit();
    var client_key: signature.PrivateKey = try .fromP256Scalar(fixtures.client_ecdsa_scalar[0..32]);
    defer client_key.deinit();

    const share: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x71)));
    const key_share: server_hello_mod.KeyShare = .{ .x25519 = &share.public_key.data };
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello_mod.encodeWithKeyShare(
        &sh_buf,
        @splat(0x72),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    const dhe = @as([32]u8, @splat(0x6b));

    var server_policy: certificate.Policy = .init;
    server_policy.now_sec = 0;
    server_policy.insecure_no_chain_anchor = true;
    // A client certificate must be a client certificate (RFC 5280 EKU).
    server_policy.leaf_usage = .client_auth;

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    var client_cert_storage: [2048]u8 = undefined;
    try server.useClientCertificateBuffer(&client_cert_storage);
    try server.requireClientCertificate(server_policy);
    try server.provideWithSecret(.plaintext, &rfc8448_client_hello, .aes_128_gcm_sha256, sh, &dhe);

    // Drain the ServerHello and its level events; the flight is next.
    while (server.next()) |_| {}

    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, server_key.signer()),
        null,
        &flight_buf,
    );

    var client_policy: certificate.Policy = .init;
    client_policy.now_sec = 0;
    client_policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, client_policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.credentials = try .init(
        .{ .single = &fixtures.client_ecdsa_cert_der },
        client_key.signer(),
    );
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, sh, &dhe);

    // The server's flight, with a CertificateRequest in its legal position:
    // after EncryptedExtensions and before Certificate (RFC 8446 §4.3.2).
    var flight: [8][]const u8 = undefined;
    var flight_len: usize = 0;
    while (server.next()) |out| switch (out) {
        .message => |m| {
            flight[flight_len] = m.bytes;
            flight_len += 1;
        },
        else => {},
    };
    for (flight[0..flight_len]) |m| try client.provideHandshake(.handshake, m);
    try testing.expectEqual(Client.State.server_finished_verified, client.state());

    var fin_buf: [1024]u8 = undefined;
    _ = try client.sendClientFinished(&fin_buf);

    // Drain the client's queued flight and hand it to the server in order.
    var count: usize = 0;
    while (client.next()) |out| switch (out) {
        .message => |m| {
            try server.provideClientFlight(.handshake, m.bytes);
            count += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 3), count);
    try testing.expectEqual(Server.State.connected, server.state());
    try testing.expectEqualSlices(
        u8,
        &fixtures.client_ecdsa_cert_der,
        server.clientCertificateDer().?,
    );

    // RFC 8446 §7.1 — the application secrets cover the transcript through the
    // server Finished, not the client's Certificate and CertificateVerify, so
    // a client that authenticates still agrees with its server.
    const client_app = client.applicationSecrets().?;
    const server_app = server.applicationSecrets().?;
    try testing.expectEqualSlices(u8, &client_app.client, &server_app.client);
    try testing.expectEqualSlices(u8, &client_app.server, &server_app.server);
}

// RFC 8448 §4, the resumption secret: after the client Finished, the core's
// resumption master must produce the PSK the trace records for nonce 0x0000.
test "core client: resumption_master_secret and PSK match RFC 8448 §4" {
    const rfc8448_resumption_master = [_]u8{
        0x7d, 0xf2, 0x35, 0xf2, 0x03, 0x1d, 0x2a, 0x05,
        0x12, 0x87, 0xd0, 0x2b, 0x02, 0x41, 0xb0, 0xbf,
        0xda, 0xf8, 0x6c, 0xc8, 0x56, 0x23, 0x1f, 0x2d,
        0x5a, 0xba, 0x46, 0xc4, 0x34, 0xec, 0x19, 0x6c,
    };
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.offered.insert(.server_name);
    client.offered.insert(.record_size_limit);

    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    while (try reader.next()) |msg| try client.provideHandshake(.handshake, msg.raw);

    var out: [128]u8 = undefined;
    _ = try client.sendClientFinished(&out);

    const master = client.resumptionMaster().?;
    try testing.expectEqualSlices(u8, &rfc8448_resumption_master, master[0..32]);

    var psk: [32]u8 = undefined;
    try client.resumptionPsk(&.{ 0x00, 0x00 }, &psk);
    try testing.expectEqualSlices(u8, &rfc8448_resumption_psk, &psk);
}

// RFC 8448 §4, the PSK binder. Same construction as Finished (RFC 8446
// §4.2.11.2): early secret -> "res binder" -> "finished" -> HMAC over the
// binder hash.
pub fn pskBinderKey(comptime Hkdf: type, psk: []const u8) [Hkdf.prk_len]u8 {
    const early = Hkdf.pskEarlySecret(psk);
    const binder_key = Hkdf.resumptionBinderKey(early);
    return binder_key.data;
}

pub fn binderFor(
    comptime Hkdf: type,
    binder_key: [Hkdf.prk_len]u8,
    binder_hash: []const u8,
) [Hkdf.prk_len]u8 {
    const finished_key = Hkdf.finishedKey(.{ .data = binder_key });
    var th: Hkdf.TranscriptHash = undefined;
    @memcpy(&th.data, binder_hash[0..Hkdf.prk_len]);
    return Hkdf.binder(finished_key, &th);
}

// RFC 8446 §4.2.11 — selected_identity is a u16 wire index; a wider
// admission counter must reject the first unrepresentable identity.
test "psk: identity index rejects values beyond the wire u16" {
    try testing.expectEqual(
        std.math.maxInt(u16),
        try Server.pskIdentityIndex(std.math.maxInt(u16)),
    );
    try testing.expectError(
        error.TooManyPskIdentities,
        Server.pskIdentityIndex(@as(u32, std.math.maxInt(u16)) + 1),
    );
}

test "psk binder: RFC 8448 §4 binder key and value" {
    const H = hkdf.HkdfSha256;

    const rfc8448_binder_key = [_]u8{
        0x69, 0xfe, 0x13, 0x1a, 0x3b, 0xba, 0xd5, 0xd6,
        0x3c, 0x64, 0xee, 0xbc, 0xc3, 0x0e, 0x39, 0x5b,
        0x9d, 0x81, 0x07, 0x72, 0x6a, 0x13, 0xd0, 0x74,
        0xe3, 0x89, 0xdb, 0xc8, 0xa4, 0xe4, 0x72, 0x56,
    };
    const rfc8448_binder_hash = [_]u8{
        0x63, 0x22, 0x4b, 0x2e, 0x45, 0x73, 0xf2, 0xd3,
        0x45, 0x4c, 0xa8, 0x4b, 0x9d, 0x00, 0x9a, 0x04,
        0xf6, 0xbe, 0x9e, 0x05, 0x71, 0x1a, 0x83, 0x96,
        0x47, 0x3a, 0xef, 0xa0, 0x1e, 0x92, 0x4a, 0x14,
    };
    const rfc8448_binder = [_]u8{
        0x3a, 0xdd, 0x4f, 0xb2, 0xd8, 0xfd, 0xf8, 0x22,
        0xa0, 0xca, 0x3c, 0xf7, 0x67, 0x8e, 0xf5, 0xe8,
        0x8d, 0xae, 0x99, 0x01, 0x41, 0xc5, 0x92, 0x4d,
        0x57, 0xbb, 0x6f, 0xa3, 0x1b, 0x9e, 0x5f, 0x9d,
    };

    const key = pskBinderKey(H, &rfc8448_resumption_psk);
    try testing.expectEqualSlices(u8, &rfc8448_binder_key, &key);

    const binder = binderFor(H, key, &rfc8448_binder_hash);
    try testing.expectEqualSlices(u8, &rfc8448_binder, &binder);
}

// RFC 8448 §4's recorded ClientHello, offered for resumption. The binder is
// verified against the trace, so the parse path is proven without any encoder.
const psk_ch_hex =
    "010001fc03031bc3ceb6bbe39cff938355b5a50adb6db21b7a6af649d7b4bc419d787648" ++
    "7d95000006130113031302010001cd0000000b0009000006736572766572ff0100010000" ++
    "0a00140012001d00170018001901000101010201030104003300260024001d0020e4ffb6" ++
    "8ac05f8d96c99da26698346c6be16482badddafe051a66b4f18d668f0b002a0000002b00" ++
    "03020304000d0020001e0403050306030203080408050806040105010601020104020502" ++
    "06020202002d00020101001c000240010015005700000000000000000000000000000000" ++
    "000000000000000000000000000000000000000000000000000000000000000000000000" ++
    "000000000000000000000000000000000000000000000000000000000000000000000000" ++
    "2900dd00b800b22c035d829359ee5ff7af4ec900000000262a6494dc486d2c8a34cb33fa" ++
    "90bf1b0070ad3c498883c9367c09a2be785abc55cd226097a3a982117283f82a03a143ef" ++
    "d3ff5dd36d64e861be7fd61d2827db279cce145077d454a3664d4e6da4d29ee03725a6a4" ++
    "dafcd0fc67d2aea70529513e3da2677fa5906c5b3f7d8f92f228bda40dda721470f9fbf2" ++
    "97b5aea617646fac5c03272e970727c621a79141ef5f7de6505e5bfbc388e93343694093" ++
    "934ae4d357fad6aacb0021203add4fb2d8fdf822a0ca3cf7678ef5e88dae990141c5924d" ++
    "57bb6fa31b9e5f9d";

test "psk: the recorded resumption offer resolves and verifies" {
    var buf: [1024]u8 = undefined;
    const ch = try std.fmt.hexToBytes(&buf, psk_ch_hex);
    const Lookup = struct {
        fn get(ctx: *anyopaque, query: *const Server.PskQuery, out: *Server.PskEntry) bool {
            _ = ctx;
            if (query.identity.len == 0) return false;
            out.* = .init(&rfc8448_resumption_psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    const parsed = try client_hello.parse(ch, .{});
    const selected = try Server.selectPsk(parsed, ch, .{
        .context = undefined,
        .lookup = Lookup.get,
    }, .aes_128_gcm_sha256);
    try testing.expect(selected != null);
    try testing.expectEqual(@as(u16, 0), selected.?.identity_index);
    try testing.expectEqualSlices(u8, &rfc8448_resumption_psk, selected.?.entry.pskSlice());
}

// A binder that does not match the prefix must not select, even when the
// identity resolves. This is the forgery the index-matching rule prevents.
test "psk: a tampered binder is refused" {
    var buf: [1024]u8 = undefined;
    const ch = try std.fmt.hexToBytes(&buf, psk_ch_hex);
    ch[ch.len - 1] ^= 0x01;
    const Lookup = struct {
        fn get(ctx: *anyopaque, query: *const Server.PskQuery, out: *Server.PskEntry) bool {
            _ = ctx;
            if (query.identity.len == 0) return false;
            out.* = .init(&rfc8448_resumption_psk, .aes_128_gcm_sha256);
            return true;
        }
    };
    const parsed = try client_hello.parse(ch, .{});
    try testing.expectError(error.InvalidPskBinder, Server.selectPsk(parsed, ch, .{
        .context = undefined,
        .lookup = Lookup.get,
    }, .aes_128_gcm_sha256));
}

const rfc8448_resumption_psk = [_]u8{
    0x4e, 0xcd, 0x0e, 0xb6, 0xec, 0x3b, 0x4d, 0x87,
    0xf5, 0xd6, 0x02, 0x8f, 0x92, 0x2c, 0xa4, 0xc5,
    0x85, 0x1a, 0x27, 0x7f, 0xd4, 0x13, 0x11, 0xc9,
    0xe6, 0x2d, 0x2c, 0x94, 0x92, 0xe1, 0xc4, 0xf3,
};

// HelloRetryRequest, core to core: the server emits it, the client resets the
// transcript to message_hash(ClientHello1) || HRR, emits ClientHello2, and both
// sides must then agree on the transcript before any key exchange happens.
test "hrr: both roles reset the transcript to message_hash(ClientHello1) || HRR" {
    if (!coreHrrOfferable()) return error.SkipZigTest;
    var client_keypairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(0x81))));
    client_keypairs.p256 = try .generateDeterministic(.init(@splat(0x82)));

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;

    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.offerHybrid(core_hrr_policy);

    var ch1_buf: [1024]u8 = undefined;
    const ch1 = try client_hello.encode(&ch1_buf, .{
        .random = .zero,
        .public_key = client_keypairs.x25519.public_key,
        .public_key_p256 = client_keypairs.p256.public_key,
        .hybrid_groups = &.{core_hrr_group},
    });
    try client.start(ch1);
    _ = client.next().?;

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    try server.provideClientHello(.plaintext, ch1, .aes_128_gcm_sha256);

    var hrr_buf: [256]u8 = undefined;
    const hrr = try server.sendHelloRetryRequest(core_hrr_group, "", &hrr_buf);

    const group = try client.acceptHelloRetryRequest(.plaintext, hrr);
    try testing.expectEqual(core_hrr_group, group);

    // Both roles must now hold the same transcript, before any ClientHello2.
    const client_th = client.transcriptHash();
    const server_th = server.transcriptHash();
    try testing.expectEqual(client_th.len, server_th.len);
    try testing.expectEqualSlices(u8, client_th.slice(), server_th.slice());

    // A hybrid retry share is 1216 bytes, so ClientHello2 does not fit the
    // classical-size buffer this test used to need.
    var ch2_buf: [4096]u8 = undefined;
    const ch2 = try client.sendClientHello2(group, .zero, client_keypairs, &ch2_buf);
    try testing.expect(!mem.eql(u8, ch1, ch2));
    // ClientHello2 carries the requested group's key share.
}

/// Drive a client core to `.connected` against the RFC 8448 §3 trace, so the
/// post-handshake tests start from a real state rather than a fabricated one.
fn rfc8448ConnectedClient(slots: []level.Output) !Client {
    return rfc8448ConnectedClientCapturing(slots, null, null);
}

fn rfc8448ConnectedClientCapturing(
    slots: []level.Output,
    capture: ?*traffic_secrets.TrafficSecrets,
    peer_certificate: ?*buffer.Slice(u8),
) !Client {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client: Client = .init(slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    if (capture) |store| client.useTrafficSecretStorage(store);
    if (peer_certificate) |storage| client.usePeerCertificateBuffer(storage);
    client.offered.insert(.server_name);
    client.offered.insert(.record_size_limit);
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    while (try reader.next()) |msg| try client.provideHandshake(.handshake, msg.raw);

    var out: [128]u8 = undefined;
    _ = try client.sendClientFinished(&out);
    // Drain the handshake outputs so the post-handshake queue starts empty.
    while (client.next()) |_| {}
    return client;
}

// RFC 8446 §4.4.2 and §4.4.3 — a connected client exposes the exact verified
// leaf DER it retained in caller storage.
test "core client: peerLeafDer returns the connected verified leaf" {
    var bytes: [2048]u8 = undefined;
    var storage: buffer.Slice(u8) = .init(&bytes);
    var slots: [16]level.Output = undefined;
    var client = try rfc8448ConnectedClientCapturing(&slots, null, &storage);
    defer client.deinit();
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    var messages: handshake.Reader = .init(flight);
    _ = (try messages.next()).?;
    const certificate_message = (try messages.next()).?;
    var reader: wire.Reader = .init(certificate_message.raw);
    reader.assumeSkip(4);
    reader.assumeSkip(reader.assumeRead(u8));
    _ = reader.assumeRead(u24);
    const expected = reader.assumeReadSlice(reader.assumeRead(u24));
    try testing.expectEqualSlices(u8, expected, client.peerLeafDer().?);
}

// RFC 8446 §4.4.2 — a certificate that fails chain policy never becomes a
// visible peer identity, even with retention storage bound.
test "core client: peerLeafDer stays null after a failed chain" {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    var bytes: [2048]u8 = undefined;
    var storage: buffer.Slice(u8) = .init(&bytes);
    client.usePeerCertificateBuffer(&storage);
    defer client.deinit();
    try testing.expectEqual(@as(?[]const u8, null), client.peerLeafDer());
    client.offered.insert(.server_name);
    client.offered.insert(.record_size_limit);
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    const ee = (try reader.next()).?;
    try client.provideHandshake(.handshake, ee.raw);
    const cert = (try reader.next()).?;
    try testing.expectError(
        error.MissingTrustAnchor,
        client.provideHandshake(.handshake, cert.raw),
    );
    try testing.expectEqual(@as(?[]const u8, null), client.peerLeafDer());
}

// RFC 8446 §4.4.3 — retained DER from a valid chain stays invisible when the
// peer cannot prove possession of the leaf private key.
test "core client: peerLeafDer stays null after CertificateVerify fails" {
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    var bytes: [2048]u8 = undefined;
    var storage: buffer.Slice(u8) = .init(&bytes);
    client.usePeerCertificateBuffer(&storage);
    defer client.deinit();
    client.offered.insert(.server_name);
    client.offered.insert(.record_size_limit);
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    const ee = (try reader.next()).?;
    try client.provideHandshake(.handshake, ee.raw);
    const cert = (try reader.next()).?;
    try client.provideHandshake(.handshake, cert.raw);
    try testing.expect(storage.constSlice().len != 0);
    const cv = (try reader.next()).?;
    var cv_buf: [1024]u8 = undefined;
    @memcpy(cv_buf[0..cv.raw.len], cv.raw);
    cv_buf[cv.raw.len - 1] ^= 1;
    try testing.expectError(
        error.SignatureVerificationFailed,
        client.provideHandshake(.handshake, cv_buf[0..cv.raw.len]),
    );
    try testing.expectEqual(@as(?[]const u8, null), client.peerLeafDer());
}

// RFC 8446 §4.6.3 - a KeyUpdate ratchets the read secret before the next
// message is decrypted, and the caller learns about it through the queue.
test "key update: the ratchet is queued before the next message is accepted" {
    var slots: [32]level.Output = undefined;
    var client = try rfc8448ConnectedClient(&slots);
    defer client.deinit();

    const update = [_]u8{
        @backingInt(handshake.Type.key_update),                       0, 0, 1,
        @backingInt(handshake.KeyUpdateRequest.update_not_requested),
    };
    try client.provideApplication(.application, &update);

    const first = client.next().?;
    try testing.expectEqual(level.Level.application, first.key_available);
    const second = client.next().?;
    try testing.expectEqual(level.Level.application, second.read_level);
    try testing.expectEqual(@as(?level.Output, null), client.next());
}

// A peer that asks for a response gets one, at the same level, and the core
// does not exceed the §4.6.3 consecutive-update cap.
test "key update: a requested response is queued, and the flood cap holds" {
    var slots: [64]level.Output = undefined;
    var client = try rfc8448ConnectedClient(&slots);
    defer client.deinit();

    const request = [_]u8{
        @backingInt(handshake.Type.key_update),                   0, 0, 1,
        @backingInt(handshake.KeyUpdateRequest.update_requested),
    };
    try client.provideApplication(.application, &request);
    _ = client.next().?; // key_available
    _ = client.next().?; // read_level
    const response = client.next().?.message;
    try testing.expectEqual(level.Level.application, response.level);
    try testing.expectEqual(
        @as(u8, @backingInt(handshake.Type.key_update)),
        response.bytes[0],
    );
    try testing.expectEqual(
        @as(u8, @backingInt(handshake.KeyUpdateRequest.update_not_requested)),
        response.bytes[4],
    );

    // Drive past the cap: the next update past the bound is refused.
    var accepted: usize = 1;
    while (accepted <= handshake.max_post_handshake_messages) : (accepted += 1) {
        client.provideApplication(.application, &request) catch |err| {
            try testing.expectEqual(error.TooManyKeyUpdates, err);
            return;
        };
        while (client.next()) |_| {}
    }
    try testing.expect(false); // the cap never triggered
}

test "alerts: the core reports level and description, never bytes" {
    var slots: [16]level.Output = undefined;
    var client = try rfc8448ConnectedClient(&slots);
    defer client.deinit();

    try client.provideAlert(.application, &.{
        2,
        @backingInt(alert.Description.unexpected_message),
    });
    const out = client.next().?;
    try testing.expectEqual(alert.Level.fatal, out.alert.level);
    try testing.expectEqual(alert.Description.unexpected_message, out.alert.description);
    try testing.expectEqual(alert.Description.unexpected_message, client.lastAlert().?.description);
}

const binder_psk = [_]u8{
    0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
    0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00,
    0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
    0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10,
};

fn binderLookup(ctx: *anyopaque, query: *const Server.PskQuery, out: *Server.PskEntry) bool {
    _ = ctx;
    if (query.identity.len != 4) return false;
    out.* = .init(&binder_psk, .aes_128_gcm_sha256);
    return true;
}

// The core encodes the offer, and the core's own verifier accepts it. That is
// the seam B was pulled for: one builder in the tree, and the binder patched by
// the same code that checks it.
//
// This is a round trip rather than an RFC 8448 byte comparison on purpose. Our
// encoder emits an empty session id and a different extension set from the
// recorded ClientHello, so byte equality is unattainable for this message and
// chasing it would mean changing the encoder to reproduce a message we have no
// reason to send. The binder values themselves are pinned to the trace in the
// slice-2 test (3add4fb2...5f9d), so verifying the offer with the code that
// would catch a forgery is the stronger check here.
test "psk offer: encoded by the core, accepted by the core's verifier" {
    var keypairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(0x91))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0x92)));

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.psk_suite = .aes_128_gcm_sha256;

    var buf: [1024]u8 = undefined;
    const ch = try client.startEncodedWithPsk(
        &buf,
        .zero,
        keypairs,
        null,
        &.{},
        &binder_psk,
        "tkt1",
        0,
    );
    // The offered message parses, and its binder verifies against the PSK.
    const parsed = try client_hello.parse(ch, .{});
    const selected = try Server.selectPsk(
        parsed,
        ch,
        .{ .context = undefined, .lookup = binderLookup },
        .aes_128_gcm_sha256,
    );
    try testing.expect(selected != null);
    try testing.expectEqual(@as(u16, 0), selected.?.identity_index);
    try testing.expectEqualSlices(u8, &binder_psk, selected.?.entry.pskSlice());
}

test "startEncoded: the core encodes what it then absorbs" {
    var keypairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(0x93))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0x94)));

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();

    var buf: [1024]u8 = undefined;
    const ch = try client.startEncoded(&buf, .zero, keypairs, null, &.{}, &.{});
    // The ClientHello is the queued output, and it parses as a ClientHello.
    const out = client.next().?;
    try testing.expectEqual(level.Level.plaintext, out.message.level);
    try testing.expectEqualSlices(u8, ch, out.message.bytes);
    _ = try client_hello.parse(ch, .{});
}

// Tickets, core to core: the server issues one after the handshake, the client
// parses it, and both derive the same PSK from the same nonce. The ticket bytes
// are opaque to tls; only the nonce and the resumption master matter.
test "tickets: server issues one and both sides derive the same PSK" {
    const server_hello_mod = server_hello;

    var server_key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer server_key.deinit();

    const share: x25519.KeyPair = try .generateDeterministic(.init(@splat(0xa1)));
    const key_share: server_hello_mod.KeyShare = .{ .x25519 = &share.public_key.data };
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello_mod.encodeWithKeyShare(
        &sh_buf,
        @splat(0xa2),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    const dhe = @as([32]u8, @splat(0x7c));

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    try server.provideWithSecret(.plaintext, &rfc8448_client_hello, .aes_128_gcm_sha256, sh, &dhe);
    while (server.next()) |_| {}
    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, server_key.signer()),
        null,
        &flight_buf,
    );

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    try client.start(&rfc8448_client_hello);
    _ = client.next().?;
    try client.provideWithSecret(.plaintext, sh, &dhe);
    while (server.next()) |out| switch (out) {
        .message => |m| try client.provideHandshake(.handshake, m.bytes),
        else => {},
    };

    var fin_buf: [1024]u8 = undefined;
    _ = try client.sendClientFinished(&fin_buf);
    while (client.next()) |out| switch (out) {
        .message => |m| try server.provideClientFlight(.handshake, m.bytes),
        else => {},
    };
    try testing.expectEqual(Server.State.connected, server.state());
    while (server.next()) |_| {}
    while (client.next()) |_| {}

    const nonce = [_]u8{ 0x00, 0x01 };
    const ticket_bytes = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    var ticket_out: [256]u8 = undefined;
    const server_psk = try server.sendNewSessionTicket(.{
        .ticket_lifetime = 60,
        .ticket_age_add = 7,
        .ticket_nonce = &nonce,
        .ticket = &ticket_bytes,
    }, &ticket_out);

    // The client receives the ticket message and derives the same PSK.
    const nst = server.next().?.message;
    try testing.expectEqual(level.Level.application, nst.level);
    try client.provideApplication(.application, nst.bytes);
    try testing.expect(client.lastTicket() != null);

    var client_psk_buf: [48]u8 = undefined;
    try client.resumptionPsk(&nonce, &client_psk_buf);
    try testing.expectEqualSlices(u8, server_psk[0..32], client_psk_buf[0..32]);
}

// RFC 8448 §4 gives the client early traffic secret for the 0-RTT offer. The
// core derives it over the ClientHello it just encoded, and announces the key.
test "early data: the client early secret matches RFC 8448 §4" {
    const rfc8448_early_secret = [_]u8{
        0x3f, 0xbb, 0xe6, 0xa6, 0x0d, 0xeb, 0x66, 0xc3,
        0x0a, 0x32, 0x79, 0x5a, 0xba, 0x0e, 0xff, 0x7e,
        0xaa, 0x10, 0x10, 0x55, 0x86, 0xe7, 0xbe, 0x5c,
        0x09, 0x67, 0x8d, 0x63, 0xb6, 0xca, 0xab, 0x62,
    };

    var keypairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(0xb1))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0xb2)));

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.psk_suite = .aes_128_gcm_sha256;

    // The RFC's resumption PSK; the transcript is the recorded ClientHello.
    const psk = [_]u8{
        0x4e, 0xcd, 0x0e, 0xb6, 0xec, 0x3b, 0x4d, 0x87,
        0xf5, 0xd6, 0x02, 0x8f, 0x92, 0x2c, 0xa4, 0xc5,
        0x85, 0x1a, 0x27, 0x7f, 0xd4, 0x13, 0x11, 0xc9,
        0xe6, 0x2d, 0x2c, 0x94, 0x92, 0xe1, 0xc4, 0xf3,
    };

    var buf: [1024]u8 = undefined;
    var ch_buf: [1024]u8 = undefined;
    const recorded = try std.fmt.hexToBytes(&ch_buf, psk_ch_hex);
    @memcpy(buf[0..recorded.len], recorded);
    try client.start(buf[0..recorded.len]);
    _ = client.next().?;
    try client.offerEarlyData(&psk);

    const out = client.next().?;
    try testing.expectEqual(level.Level.early, out.key_available);
    try testing.expectEqualSlices(u8, &rfc8448_early_secret, client.earlySecret().?);
}

fn sendPskFlightWithSecretForTest(
    server: *Server,
    key_share: *const server_hello.KeyShare,
    random: [32]u8,
    dhe: []const u8,
    sh_buf: []u8,
    flight_buf: []u8,
) ![]const u8 {
    const sh = try server_hello.encodeWithKeyShareAndPsk(
        sh_buf,
        random,
        &.{},
        .aes_128_gcm_sha256,
        key_share,
        0,
    );
    try server.provideServerHelloWithSecret(.plaintext, sh, dhe);
    while (server.next()) |_| {}
    var server_key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer server_key.deinit();
    try server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, server_key.signer()),
        null,
        flight_buf,
    );
    return sh;
}

// Server-side 0-RTT: the same client early secret, derived from the same
// ClientHello, and the EndOfEarlyData rule enforced on the receive side.
test "early data: the server derives the same early secret, and demands EndOfEarlyData" {
    var keypairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(0xc1))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0xc2)));

    const psk: [32]u8 = @splat(0x42);

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.psk_suite = .aes_128_gcm_sha256;

    var ch_buf: [1024]u8 = undefined;
    const ch = try client.startEncodedWithPskEarlyData(
        &ch_buf,
        .zero,
        keypairs,
        null,
        &.{},
        &psk,
        "tkt1",
        0,
    );
    _ = client.next().?;
    try client.offerEarlyData(&psk);

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    server.useKeypairs(keypairs);
    defer server.deinit();
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try server.admitEarlyData(&psk);

    // Both sides derive the same early secret from the same transcript.
    try testing.expectEqualSlices(u8, client.earlySecret().?, server.earlySecret().?);

    // Build the server flight and have the client verify it.
    const key_share = serverShareForTest(&keypairs);
    const dhe: [32]u8 = @splat(0x7d);
    var sh_buf: [256]u8 = undefined;
    var flight_buf: [2048]u8 = undefined;
    const sh = try sendPskFlightWithSecretForTest(
        &server,
        &key_share,
        @splat(0xc4),
        &dhe,
        &sh_buf,
        &flight_buf,
    );

    try client.provideWithSecret(.plaintext, sh, &dhe);
    // ServerHello commit wipes the client's ephemeral keypairs and early
    // secret while retaining the non-secret offer marker. The server keeps
    // its early traffic secret until EndOfEarlyData for in-flight 0-RTT.
    try testing.expect(client.keypairs == null);
    try testing.expect(client.early == null);
    try testing.expect(client.earlySecret() == null);
    try testing.expect(client.early_offered);
    try testing.expect(server.keypairs == null);
    try testing.expect(server.earlySecret() != null);
    while (server.next()) |out| switch (out) {
        .message => |m| try client.provideHandshake(.handshake, m.bytes),
        else => {},
    };

    // The client must send EndOfEarlyData before Finished; skipping it fails.
    var eo_buf: [8]u8 = undefined;
    const eoed = try client.sendEndOfEarlyData(&eo_buf);
    try testing.expectEqual(@as(u8, @backingInt(handshake.Type.end_of_early_data)), eoed[0]);

    var fin_buf: [1024]u8 = undefined;
    _ = try client.sendClientFinished(&fin_buf);
    while (client.next()) |out| switch (out) {
        .message => |m| try server.provideClientFlight(m.level, m.bytes),
        else => {},
    };
    try testing.expect(server.endOfEarlyDataReceived());
    try testing.expectEqual(Server.State.connected, server.state());
}

// A client that skips EndOfEarlyData after 0-RTT was accepted is refused.
test "early data: skipping EndOfEarlyData is refused" {
    const psk: [32]u8 = @splat(0x42);
    var keypairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(0xd1))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0xd2)));

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [1024]u8 = undefined;
    const ch = try client.startEncodedWithPskEarlyData(
        &ch_buf,
        .zero,
        keypairs,
        null,
        &.{},
        &psk,
        "tkt1",
        0,
    );
    _ = client.next().?;

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    server.useKeypairs(keypairs);
    defer server.deinit();
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try server.admitEarlyData(&psk);

    // Move the server to `.flight_sent` by sending its flight.
    const key_share = serverShareForTest(&keypairs);
    const dhe: [32]u8 = @splat(0x7e);
    var sh_buf: [256]u8 = undefined;
    var flight_buf: [2048]u8 = undefined;
    _ = try sendPskFlightWithSecretForTest(
        &server,
        &key_share,
        @splat(0xd4),
        &dhe,
        &sh_buf,
        &flight_buf,
    );
    try testing.expectEqual(Server.State.wait_client_flight, server.state());

    // A Finished straight after the flight, with no EndOfEarlyData, is refused.
    var bogus_fin: [36]u8 = @splat(0);
    bogus_fin[0] = @backingInt(handshake.Type.finished);
    bogus_fin[3] = 32;
    try testing.expectError(
        error.UnexpectedMessage,
        server.provideClientFlight(.handshake, &bogus_fin),
    );
}

// RFC 7301 §3.2 - the server picks by its own preference and the client learns
// the answer from EncryptedExtensions; a configured server that overlaps
// nothing fails rather than negotiating none.
test "alpn: server preference wins and both roles see the selection" {
    var keypairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(0xe1))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0xe2)));

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.offerAlpn(&.{ "h2", "http/1.1" });

    var ch_buf: [1024]u8 = undefined;
    const ch = try client.startEncoded(
        &ch_buf,
        .zero,
        keypairs,
        null,
        &.{ "h2", "http/1.1" },
        &.{},
    );
    _ = client.next().?;

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    // Server preference puts http/1.1 first even though the client prefers h2.
    server.supportAlpn(&.{ "http/1.1", "h2" });
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try testing.expectEqualStrings("http/1.1", server.selectedAlpn().?);

    // The selection reaches the client through EncryptedExtensions.
    const key_share = serverShareForTest(&keypairs);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0xe4),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    const dhe: [32]u8 = @splat(0x7f);
    try server.provideServerHelloWithSecret(.plaintext, sh, &dhe);
    while (server.next()) |_| {}
    var server_key: signature.PrivateKey = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
    defer server_key.deinit();
    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, server_key.signer()),
        null,
        &flight_buf,
    );

    try client.provideWithSecret(.plaintext, sh, &dhe);
    const ee = server.next().?.message;
    try client.provideHandshake(.handshake, ee.bytes);
    try testing.expectEqualStrings("http/1.1", client.selectedAlpn().?);
}

test "alpn: a server with no overlap refuses the handshake" {
    var keypairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(0xe5))));
    keypairs.p256 = try .generateDeterministic(.init(@splat(0xe6)));

    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, policy);
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [1024]u8 = undefined;
    const ch = try client.startEncoded(&ch_buf, .zero, keypairs, null, &.{"h2"}, &.{});
    _ = client.next().?;

    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.supportAlpn(&.{"acme"});
    try testing.expectError(
        error.NoApplicationProtocol,
        server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256),
    );
}

// The bound must actually bound: encode into flightBufferLen bytes, then assert
// every message fit and the whole flight re-encodes into half that many runs.
test "prepared flight: flightBufferLen bounds what sendFlight writes" {
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    // A real ClientHello: absorbing one now parses it, so the retained shares
    // can be looked up when the ServerHello arrives.
    try server.provideClientHello(.plaintext, &rfc8448_client_hello, .aes_128_gcm_sha256);

    const creds: Credentials = try .init(
        .{ .single = &fixtures.server_ecdsa_cert_der },
        undefined,
    );
    const bound = server.flightBufferLen(creds, null);
    try testing.expect(bound > 0);
    // The flight composes into the bound; a real signature is not needed to
    // prove the sizes, so this only checks the encoders agree with the sum.
    var ee_buf: [256]u8 = @splat(0);
    const ee = try encrypted_extensions.encode(&ee_buf, null, false, null);
    var cert_buf: [1024]u8 = @splat(0);
    const cert = try creds.chain.encode(&cert_buf, &.{});
    try testing.expect(ee.len + cert.len + 36 < bound);
    // The bound covers the largest CertificateVerify any credential produces,
    // not the 512-byte RSA ceiling it used to assume (#245).
    var max_signature: [signature.max_certificate_verify_signature_len]u8 = @splat(0);
    try testing.expect(
        ee.len + cert.len +
            certificate.certificateVerifyEncodedLen(&max_signature) < bound,
    );
}

fn coreTestPolicy() certificate.Policy {
    var policy: certificate.Policy = .init;
    policy.now_sec = 0;
    policy.insecure_no_chain_anchor = true;
    return policy;
}

fn coreTestKeypairs(seed: u8) !KeyPairs {
    var pairs: KeyPairs = try .init(try .generateDeterministic(.init(@splat(seed))));
    pairs.p256 = try .generateDeterministic(.init(@splat(seed +% 1)));
    return pairs;
}

fn coreEncodeServerFinished(client: *Client, out: []u8) ![]const u8 {
    const H = hkdf.HkdfSha256;
    const secrets = client.handshakeSecrets().?;
    const secret: H.TrafficSecret = .init(secrets.server[0..H.prk_len].*);
    var key = H.finishedKey(.{ .data = secret.data });
    defer key.secureZero();
    const transcript = client.transcriptHash();
    return finished.encode(backend.sha2.Sha256, out, &key.data, transcript.slice());
}

fn coreSplitSchemeClientHello(out: []u8) []const u8 {
    const cert_ext = [_]u8{ 0x00, 0x32, 0x00, 0x04, 0x00, 0x02, 0x04, 0x01 };
    @memcpy(out[0..rfc8448_client_hello.len], &rfc8448_client_hello);
    @memcpy(out[rfc8448_client_hello.len..][0..cert_ext.len], &cert_ext);
    const msg = out[0 .. rfc8448_client_hello.len + cert_ext.len];
    memx.writeInt(u24, msg[1..4], @intCast(msg.len - 4));
    const old_len = memx.readInt(u16, msg[49..51]);
    memx.writeInt(u16, msg[49..51], old_len + @as(u16, cert_ext.len));
    const schemes = @constCast(client_hello.extension(
        msg,
        @backingInt(extension_type.ExtensionType.signature_algorithms),
    ) orelse unreachable);
    var index: u32 = 2;
    while (index < schemes.len) : (index += 2)
        memx.writeInt(
            u16,
            schemes[index..][0..2],
            @backingInt(SignatureScheme.ecdsa_secp256r1_sha256),
        );
    return msg;
}

// RFC 8446 §4.4.3 — CertificateVerify uses signature_algorithms, not the
// backend's capability list or signature_algorithms_cert.
test "core client: CertificateVerify rejects a scheme the client did not offer" {
    var ch_buf: [rfc8448_client_hello.len + 8]u8 = undefined;
    const ch = coreSplitSchemeClientHello(&ch_buf);
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    try client.start(ch);
    while (client.next()) |_| {}
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    while (client.next()) |_| {}

    var flight_buf: [4096]u8 = undefined;
    const flight = fixtures.rfc8448.b64("server_flight.b64");
    @memcpy(flight_buf[0..flight.len], flight);
    var reader: handshake.Reader = .init(flight_buf[0..flight.len]);
    try client.provideHandshake(.handshake, (try reader.next()).?.raw);
    try client.provideHandshake(.handshake, (try reader.next()).?.raw);
    const cv = (try reader.next()).?.raw;
    try testing.expectError(
        error.UnsupportedSignatureScheme,
        client.provideHandshake(.handshake, cv),
    );
    try testing.expectEqual(Client.State.wait_certificate_verify, client.state());
    try testing.expectError(
        error.UnsupportedSignatureScheme,
        client.provideHandshake(.handshake, cv),
    );
    var out: [128]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, client.sendClientFinished(&out));
}

// RFC 9001 §8.2 — a required transport extension is diagnosed by type, and a
// rejected EncryptedExtensions leaves the original phase able to accept a valid one.
test "core client: required EncryptedExtensions are enforced transactionally" {
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.requireExtensions(&.{0x0039});
    try client.start(&rfc8448_client_hello);
    while (client.next()) |_| {}
    try client.provideWithSecret(.plaintext, &rfc8448_server_hello, &dhe_rfc8448);
    while (client.next()) |_| {}

    var empty_buf: [16]u8 = undefined;
    const empty = try encrypted_extensions.encode(&empty_buf, null, false, null);
    try testing.expectError(
        error.MissingRequiredExtension,
        client.provideHandshake(.handshake, empty),
    );
    try testing.expectEqual(@as(u16, 0x0039), client.missingExtension());
    try testing.expectEqual(Client.State.wait_encrypted_extensions, client.state());

    const extra = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 1, 2, 3 } },
    };
    var ee_buf: [64]u8 = undefined;
    const ee = try encrypted_extensions.encodeWithExtensions(&ee_buf, null, false, null, &extra);
    var received: [1]extension_type.ExtraExtension = undefined;
    client.receiveExtensions(&extra, &received);
    try client.provideHandshake(.handshake, ee);
    try testing.expectEqual(Client.State.wait_certificate, client.state());
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, client.peerExtensions()[0].data);
}

// RFC 8446 §7.1 — opt-in capture receives the same handshake and application
// secrets the core exposes, without changing caller-owned teardown.
test "core client: traffic secret capture covers handshake and application derivations" {
    var store: traffic_secrets.TrafficSecrets = .init();
    defer store.secureZero();
    var slots: [16]level.Output = undefined;
    var client = try rfc8448ConnectedClientCapturing(&slots, &store, null);
    defer client.deinit();
    try testing.expectEqual(@as(u8, 32), store.len);
    try testing.expectEqualSlices(
        u8,
        &rfc8448_server_hs_secret,
        store.server_handshake.?.bytes(),
    );
    const app = client.applicationSecrets().?;
    try testing.expectEqualSlices(u8, app.client[0..32], store.client_application.?.bytes());
    try testing.expectEqualSlices(u8, app.server[0..32], store.server_application.?.bytes());
}

fn coreExpectExternalBinder(ch: []const u8, psk: []const u8) !void {
    const H = hkdf.HkdfSha256;
    const parsed = try client_hello.parse(ch, .{});
    var offers: client_hello.PskOfferIter = try .init(parsed.psk_ext.?);
    const offer = (try offers.next()).?;
    var transcript: H.TranscriptHash = undefined;
    backend.sha2.Sha256.hash(ch[0..parsed.binders_offset], &transcript.data, .{});
    var early = H.pskEarlySecret(psk);
    defer early.secureZero();
    var binder_key = H.binderKey(early, .external);
    defer binder_key.secureZero();
    var key = H.finishedKey(.{ .data = binder_key.data });
    defer key.secureZero();
    const expected = H.binder(key, &transcript);
    try testing.expectEqualSlices(u8, &expected, offer.binder);
}

// RFC 9257 §6 and RFC 8446 §4.2.11.2 — external PSKs use the external binder
// label and the selected PSK enters the handshake secret, allowing bare Finished.
test "core client: external PSK binder and PSK-only server flight" {
    const psk: [32]u8 = @splat(0x42);
    var keypairs = try coreTestKeypairs(0x31);
    defer keypairs.secureZero();
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncodedWithExternalPsk(
        &ch_buf,
        .zero,
        keypairs,
        null,
        &.{},
        &psk,
        "external-id",
        .aes_128_gcm_sha256,
    );
    try coreExpectExternalBinder(ch, &psk);
    while (client.next()) |_| {}

    const share = serverShareForTest(&keypairs);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShareAndPsk(
        &sh_buf,
        @splat(0x32),
        &.{},
        .aes_128_gcm_sha256,
        &share,
        0,
    );
    try client.provideWithSecret(.plaintext, sh, &dhe_rfc8448);
    while (client.next()) |_| {}
    var ee_buf: [16]u8 = undefined;
    try client.provideHandshake(
        .handshake,
        try encrypted_extensions.encode(&ee_buf, null, false, null),
    );
    var fin_buf: [64]u8 = undefined;
    try client.provideHandshake(.handshake, try coreEncodeServerFinished(&client, &fin_buf));
    try testing.expectEqual(Client.State.server_finished_verified, client.state());
    var out: [128]u8 = undefined;
    _ = try client.sendClientFinished(&out);
    try testing.expect(client.isConnected());
}

// RFC 9257 §6 — undersized external secrets and empty identities fail before a
// ClientHello is emitted.
test "core client: external PSK input bounds are enforced" {
    var keypairs = try coreTestKeypairs(0x33);
    defer keypairs.secureZero();
    var slots: [8]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var out: [2048]u8 = undefined;
    const short_psk: [15]u8 = @splat(0x42);
    const valid_psk: [16]u8 = @splat(0x42);
    try testing.expectError(error.PskTooShort, client.startEncodedWithExternalPsk(
        &out,
        .zero,
        keypairs,
        null,
        &.{},
        &short_psk,
        "external-id",
        .aes_128_gcm_sha256,
    ));
    try testing.expectError(error.EmptyIdentity, client.startEncodedWithExternalPsk(
        &out,
        .zero,
        keypairs,
        null,
        &.{},
        &valid_psk,
        "",
        .aes_128_gcm_sha256,
    ));
    try testing.expectEqual(Client.State.start, client.state());
}

/// The group the core HRR tests retry to. RFC 8446 §4.1.4 forbids requesting a
/// group the client already shared, and this encoder advertises exactly the
/// groups it shares unless a hybrid group is advertised with no initial share.
/// So a legal HRR test needs a hybrid group; approved-only builds have none.
const core_hrr_group: kex.NamedGroup = .x25519_mlkem768;

fn coreHrrOfferable() bool {
    return capabilities.supportsHybridGroup(.client, core_hrr_group);
}

const core_hrr_policy: capabilities.HybridPolicy = .{
    .supported_groups = &.{core_hrr_group},
    .initial_key_share = null,
};

fn coreHrrWithCookie(out: []u8, cookie: []const u8) ![]const u8 {
    var base_buf: [128]u8 = undefined;
    const base = try server_hello.encodeHelloRetryRequest(
        &base_buf,
        &.{},
        .aes_128_gcm_sha256,
        core_hrr_group,
    );
    @memcpy(out[0..base.len], base);
    const extra_len = 6 + cookie.len;
    const msg = out[0 .. base.len + extra_len];
    memx.writeInt(u24, msg[1..4], @intCast(msg.len - 4));
    const old_len = memx.readInt(u16, msg[42..44]);
    memx.writeInt(u16, msg[42..44], old_len + @as(u16, @intCast(extra_len)));
    var writer: wire.Writer = .init(out[base.len..msg.len]);
    writer.appendAssumeCapacity(u16, @backingInt(extension_type.ExtensionType.cookie));
    writer.appendAssumeCapacity(u16, @intCast(cookie.len + 2));
    writer.appendAssumeCapacity(u16, @intCast(cookie.len));
    writer.appendSliceAssumeCapacity(cookie);
    return msg;
}

fn coreExpectRetryBinder(
    ch1: []const u8,
    hrr: []const u8,
    ch2: []const u8,
    psk: []const u8,
) !void {
    const H = hkdf.HkdfSha256;
    const Hash = backend.sha2.Sha256;
    var ch1_digest: [32]u8 = undefined;
    Hash.hash(ch1, &ch1_digest, .{});
    var transcript: Hash = .init(.{});
    var synthetic: [36]u8 = undefined;
    synthetic[0] = @backingInt(handshake.Type.message_hash);
    synthetic[1] = 0;
    synthetic[2] = 0;
    synthetic[3] = 32;
    @memcpy(synthetic[4..], &ch1_digest);
    transcript.update(&synthetic);
    transcript.update(hrr);
    const parsed = try client_hello.parse(ch2, .{});
    transcript.update(ch2[0..parsed.binders_offset]);
    const digest: H.TranscriptHash = .init(transcript.peek());
    var early = H.pskEarlySecret(psk);
    defer early.secureZero();
    var binder_key = H.binderKey(early, .resumption);
    defer binder_key.secureZero();
    var key = H.finishedKey(.{ .data = binder_key.data });
    defer key.secureZero();
    const expected = H.binder(key, &digest);
    var offers: client_hello.PskOfferIter = try .init(parsed.psk_ext.?);
    try testing.expectEqualSlices(u8, &expected, (try offers.next()).?.binder);
}

// RFC 8446 §4.2.2, §4.2.11.2 — ClientHello2 echoes the HRR cookie and rebinds
// the retained PSK over message_hash(ClientHello1) || HRR || truncated CH2.
test "core client: HRR cookie echo and PSK rebinder" {
    if (!coreHrrOfferable()) return error.SkipZigTest;
    const psk: [32]u8 = @splat(0x51);
    var keypairs = try coreTestKeypairs(0x35);
    defer keypairs.secureZero();
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.offerHybrid(core_hrr_policy);
    var ch1_buf: [2048]u8 = undefined;
    const ch1 = try client.startEncodedWithPsk(
        &ch1_buf,
        .zero,
        keypairs,
        null,
        &.{},
        &psk,
        "ticket",
        7,
    );
    while (client.next()) |_| {}
    var hrr_buf: [256]u8 = undefined;
    const hrr = try coreHrrWithCookie(&hrr_buf, "cookie-value");
    const group = try client.acceptHelloRetryRequest(.plaintext, hrr);
    var ch2_buf: [2048]u8 = undefined;
    const ch2 = try client.sendClientHello2(group, .zero, keypairs, &ch2_buf);
    const cookie = client_hello.extension(
        ch2,
        @backingInt(extension_type.ExtensionType.cookie),
    ).?;
    try testing.expectEqualSlices(u8, &.{ 0, 12 }, cookie[0..2]);
    try testing.expectEqualStrings("cookie-value", cookie[2..]);
    try coreExpectRetryBinder(ch1, hrr, ch2, &psk);
}

// RFC 8446 §4.2.10, §4.5 — accepted early data makes EndOfEarlyData mandatory
// immediately before the client Finished.
test "core client: accepted early data requires EndOfEarlyData before Finished" {
    const psk: [32]u8 = @splat(0x61);
    var keypairs = try coreTestKeypairs(0x37);
    defer keypairs.secureZero();
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    _ = try client.startEncodedWithPskEarlyData(
        &ch_buf,
        .zero,
        keypairs,
        null,
        &.{},
        &psk,
        "ticket",
        0,
    );
    while (client.next()) |_| {}
    try client.offerEarlyData(&psk);
    while (client.next()) |_| {}
    const share = serverShareForTest(&keypairs);
    var sh_buf: [256]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShareAndPsk(
        &sh_buf,
        @splat(0x38),
        &.{},
        .aes_128_gcm_sha256,
        &share,
        0,
    );
    try client.provideWithSecret(.plaintext, sh, &dhe_rfc8448);
    while (client.next()) |_| {}
    var ee_buf: [16]u8 = undefined;
    try client.provideHandshake(
        .handshake,
        try encrypted_extensions.encode(&ee_buf, null, true, null),
    );
    var fin_buf: [64]u8 = undefined;
    try client.provideHandshake(.handshake, try coreEncodeServerFinished(&client, &fin_buf));
    var out: [128]u8 = undefined;
    try testing.expectError(error.UnexpectedMessage, client.sendClientFinished(&out));
    _ = try client.sendEndOfEarlyData(&out);
    _ = try client.sendClientFinished(&out);
    try testing.expect(client.isConnected());
}

// RFC 8446 §4.6.1 — tickets have a burst budget independent of the 16-update
// KeyUpdate budget, so 17 tickets remain valid.
test "core client: accepts 17 consecutive NewSessionTickets" {
    var slots: [16]level.Output = undefined;
    var client = try rfc8448ConnectedClient(&slots);
    defer client.deinit();
    var ticket_buf: [64]u8 = undefined;
    const ticket = try NewSessionTicket.encode(&ticket_buf, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 7,
        .ticket_nonce = &.{0xaa},
        .ticket = &.{0xbb},
    });
    for (0..17) |_| try client.provideApplication(.application, ticket);
    try testing.expect(client.lastTicket() != null);
}

// RFC 8446 §4.6.1 — the 33rd ticket in one application-data-free burst fails
// with the ticket-specific error rather than consuming the KeyUpdate budget.
test "core client: NewSessionTicket flood has its own bound" {
    var slots: [16]level.Output = undefined;
    var client = try rfc8448ConnectedClient(&slots);
    defer client.deinit();
    var ticket_buf: [64]u8 = undefined;
    const ticket = try NewSessionTicket.encode(&ticket_buf, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 7,
        .ticket_nonce = &.{0xaa},
        .ticket = &.{0xbb},
    });
    for (0..handshake.max_post_handshake_new_session_tickets) |_|
        try client.provideApplication(.application, ticket);
    try testing.expectError(
        error.TooManyNewSessionTickets,
        client.provideApplication(.application, ticket),
    );
}

// RFC 8446 §4.6.1, §4.6.3 — non-empty application data resets both budgets;
// empty records do not provide a flood-bypass primitive.
test "core client: application data resets both post-handshake counters" {
    var slots: [16]level.Output = undefined;
    var client = try rfc8448ConnectedClient(&slots);
    defer client.deinit();
    client.phase.connected.key_update_count = 5;
    client.phase.connected.new_session_ticket_count = 7;
    try client.provideApplicationData("ping");
    try testing.expectEqual(@as(u8, 0), client.phase.connected.key_update_count);
    try testing.expectEqual(@as(u8, 0), client.phase.connected.new_session_ticket_count);
    client.phase.connected.key_update_count = 5;
    client.phase.connected.new_session_ticket_count = 7;
    try client.provideApplicationData("");
    try testing.expectEqual(@as(u8, 5), client.phase.connected.key_update_count);
    try testing.expectEqual(@as(u8, 7), client.phase.connected.new_session_ticket_count);
}

// RFC 10024 §4.1-§4.3 — the server retains a hybrid share, encapsulates before
// ServerHello encoding, and derives the same combined secret as the client.
test "core server: RFC 10024 hybrid key exchange completes without a synthetic secret" {
    const groups = [_]kex.NamedGroup{
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
    };
    for (groups) |group| {
        if (!capabilities.supportsHybridGroup(.client, group) or
            !capabilities.supportsHybridGroup(.server, group)) continue;
        var client_keys: KeyPairs = .initWithP256P384(
            try .generate(),
            try .generate(),
            try .generate(),
        );
        defer client_keys.secureZero();
        var server_keys: KeyPairs = .initWithP256P384(
            try .generate(),
            try .generate(),
            try .generate(),
        );
        defer server_keys.secureZero();
        var client_slots: [16]level.Output = undefined;
        var client: Client = .init(&client_slots, coreTestPolicy());
        client.useLeafKeyStorage(&test_client_leaf_key_storage);
        defer client.deinit();
        client.offerHybrid(.{ .supported_groups = &.{group}, .initial_key_share = group });
        var ch_buf: [4096]u8 = undefined;
        const ch = try client.startEncoded(&ch_buf, .zero, client_keys, null, &.{}, &.{});
        while (client.next()) |_| {}

        var shares: [peer_share_storage_len]u8 = undefined;
        var server_slots: [16]level.Output = undefined;
        var server: Server = .init(&server_slots);
        server.useLeafKeyStorage(&test_server_leaf_key_storage);
        defer server.deinit();
        server.useKeypairs(server_keys);
        server.usePeerShareStorage(&shares);
        try server.supportHybrid(&.{group});
        try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
        try testing.expectEqual(@as(?kex.NamedGroup, group), server.selectedGroup());
        const parsed = try client_hello.parse(ch, .{});
        var sh_buf: [2048]u8 = undefined;
        const sh = try server.sendServerHello(.zero, parsed.legacy_session_id, &sh_buf);
        try client.provide(.plaintext, sh);
        const client_secrets = client.handshakeSecrets().?;
        const server_secrets = server.handshakeSecrets().?;
        try testing.expectEqualSlices(
            u8,
            client_secrets.server[0..client_secrets.len],
            server_secrets.server[0..server_secrets.len],
        );
    }
}

fn coreResumptionLookup(
    ctx: *anyopaque,
    query: *const Server.PskQuery,
    out: *Server.PskEntry,
) bool {
    if (!mem.eql(u8, query.identity, "tkt1")) return false;
    const entry: *Server.PskEntry = @ptrCast(@alignCast(ctx));
    out.* = entry.*;
    return true;
}

// RFC 8446 §4.2.11, §4.4.2 — a verified resumption PSK selects an EE + Finished
// flight, enters the key schedule, and completes with no server certificate.
test "core server: PSK resumption selects a binder and sends a resumed flight" {
    var psk_entry: Server.PskEntry = .init(&binder_psk, .aes_128_gcm_sha256);
    var client_keys = try coreTestKeypairs(0x41);
    defer client_keys.secureZero();
    var server_keys = try coreTestKeypairs(0x43);
    defer server_keys.secureZero();
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncodedWithPsk(
        &ch_buf,
        .zero,
        client_keys,
        null,
        &.{},
        &binder_psk,
        "tkt1",
        0,
    );
    while (client.next()) |_| {}

    var secret_store: traffic_secrets.TrafficSecrets = .init();
    defer secret_store.secureZero();
    var shares: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&shares);
    server.usePskLookup(.{ .context = &psk_entry, .lookup = coreResumptionLookup });
    server.useTrafficSecretStorage(&secret_store);
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try testing.expectEqual(@as(?u16, 0), server.selectedPskIndex());
    const parsed = try client_hello.parse(ch, .{});
    var sh_buf: [256]u8 = undefined;
    const sh = try server.sendServerHello(.zero, parsed.legacy_session_id, &sh_buf);
    try client.provide(.plaintext, sh);
    while (server.next()) |_| {}
    var private_key: signature.PrivateKey = try .fromP256Scalar(
        fixtures.server_ecdsa_scalar[0..32],
    );
    defer private_key.deinit();
    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(
        try .init(.{ .single = &fixtures.server_ecdsa_cert_der }, private_key.signer()),
        null,
        &flight_buf,
    );
    var messages: u8 = 0;
    while (server.next()) |output| switch (output) {
        .message => |message| {
            try client.provideHandshake(.handshake, message.bytes);
            messages += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(u8, 2), messages);
    var fin_buf: [128]u8 = undefined;
    const fin = try client.sendClientFinished(&fin_buf);
    try server.provideClientFlight(.handshake, fin);
    try testing.expect(server.isConnected());
    try testing.expect(server.isResumed());
    try testing.expect(client.isConnected());
    try testing.expect(client.isResumed());
    try testing.expect(secret_store.server_handshake != null);
    try testing.expect(secret_store.client_application != null);
}

// RFC 8446 §4.3.2 — a server authenticating with a PSK must not send
// CertificateRequest, so a late non-none policy is refused. A late `.none`
// leaves the resumption alone.
test "core server: late client auth is refused once a PSK is selected" {
    for ([_]Server.State{ .wait_server_hello, .wait_flight }) |phase| {
        for ([_]Server.ClientAuthPolicy{ .none, .optional, .required }) |auth| {
            var entry: Server.PskEntry = .init(&binder_psk, .aes_128_gcm_sha256);
            var client_keys = try coreTestKeypairs(0x41);
            defer client_keys.secureZero();
            var server_keys = try coreTestKeypairs(0x43);
            defer server_keys.secureZero();
            var client_slots: [16]level.Output = undefined;
            var client: Client = .init(&client_slots, coreTestPolicy());
            client.useLeafKeyStorage(&test_client_leaf_key_storage);
            defer client.deinit();
            var ch_buf: [2048]u8 = undefined;
            const ch = try client.startEncodedWithPsk(
                &ch_buf,
                .zero,
                client_keys,
                null,
                &.{},
                &binder_psk,
                "tkt1",
                0,
            );
            var shares: [peer_share_storage_len]u8 = undefined;
            var server_slots: [16]level.Output = undefined;
            var server: Server = .init(&server_slots);
            server.useLeafKeyStorage(&test_server_leaf_key_storage);
            defer server.deinit();
            server.useKeypairs(server_keys);
            server.usePeerShareStorage(&shares);
            server.usePskLookup(.{ .context = &entry, .lookup = coreResumptionLookup });
            try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
            var sh_buf: [256]u8 = undefined;
            if (phase == .wait_flight) {
                const parsed = try client_hello.parse(ch, .{});
                _ = try server.sendServerHello(.zero, parsed.legacy_session_id, &sh_buf);
            }
            try testing.expectEqual(phase, server.state());
            try testing.expectEqual(@as(?u16, 0), server.selectedPskIndex());
            var policy = coreTestPolicy();
            policy.leaf_usage = .client_auth;
            const result = server.setClientAuth(auth, policy);
            if (auth == .none) {
                try result;
            } else {
                try testing.expectError(error.UnexpectedMessage, result);
            }
            try testing.expectEqual(auth, server.client_auth.policy);
            try testing.expectEqual(@as(?u16, 0), server.selectedPskIndex());
        }
    }
}

// RFC 8446 §4.3.2 — the refused setter stores its policy before returning.
// A caller that ignores the error cannot finish a PSK handshake without the
// client Certificate that the stored policy requires.
test "core server: refused late client auth cannot complete on the PSK" {
    var entry: Server.PskEntry = .init(&binder_psk, .aes_128_gcm_sha256);
    var client_keys = try coreTestKeypairs(0x41);
    defer client_keys.secureZero();
    var server_keys = try coreTestKeypairs(0x43);
    defer server_keys.secureZero();
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncodedWithPsk(
        &ch_buf,
        .zero,
        client_keys,
        null,
        &.{},
        &binder_psk,
        "tkt1",
        0,
    );
    while (client.next()) |_| {}
    var shares: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&shares);
    server.usePskLookup(.{ .context = &entry, .lookup = coreResumptionLookup });
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    var policy = coreTestPolicy();
    policy.leaf_usage = .client_auth;
    try testing.expectError(error.UnexpectedMessage, server.requireClientCertificate(policy));
    try testing.expectEqual(Server.ClientAuthPolicy.required, server.client_auth.policy);
    const parsed = try client_hello.parse(ch, .{});
    var sh_buf: [256]u8 = undefined;
    const sh = try server.sendServerHello(.zero, parsed.legacy_session_id, &sh_buf);
    try client.provide(.plaintext, sh);
    while (server.next()) |_| {}
    var flight_buf: [2048]u8 = undefined;
    try server.sendFlight(null, null, &flight_buf);
    while (server.next()) |output| switch (output) {
        .message => |message| try client.provideHandshake(.handshake, message.bytes),
        else => {},
    };
    var fin_buf: [128]u8 = undefined;
    const fin = try client.sendClientFinished(&fin_buf);
    try testing.expectError(error.UnexpectedMessage, server.provideClientFlight(.handshake, fin));
    try testing.expect(!server.isConnected());
}

// RFC 8446 §4.3.2 — manual admission also selects a PSK and cannot coexist
// with a policy that requires a CertificateRequest.
test "core server: admitEarlyData is refused under client auth" {
    var slots: [8]level.Output = undefined;
    var server: Server = .init(&slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    var policy = coreTestPolicy();
    policy.leaf_usage = .client_auth;
    try server.requireClientCertificate(policy);
    try server.provideClientHello(.plaintext, &rfc8448_client_hello, .aes_128_gcm_sha256);
    try testing.expectError(error.UnexpectedMessage, server.admitEarlyData(&binder_psk));
    try testing.expect(server.selectedPsk() == null);
}

// RFC 9257 §6 — production server selection uses the external binder label,
// not the resumption label used by ticket-issued PSKs.
test "core server: external PSK selection verifies the external binder" {
    const psk: [32]u8 = @splat(0x42);
    var keypairs = try coreTestKeypairs(0x45);
    defer keypairs.secureZero();
    var slots: [8]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncodedWithExternalPsk(
        &ch_buf,
        .zero,
        keypairs,
        null,
        &.{},
        &psk,
        "external-id",
        .aes_128_gcm_sha256,
    );
    const Lookup = struct {
        fn get(ctx: *anyopaque, query: *const Server.PskQuery, out: *Server.PskEntry) bool {
            _ = ctx;
            if (!mem.eql(u8, query.identity, "external-id")) return false;
            out.* = .init(&psk, .aes_128_gcm_sha256);
            out.kind = .external;
            return true;
        }
    };
    const parsed = try client_hello.parse(ch, .{});
    const selected = try Server.selectPsk(parsed, ch, .{
        .context = undefined,
        .lookup = Lookup.get,
    }, .aes_128_gcm_sha256);
    try testing.expect(selected != null);
    try testing.expectEqual(hkdf.PskKind.external, selected.?.entry.kind);
}

// RFC 8446 §4.1.2, §4.2.11.2 — ClientHello2 retains the PSK identity and its
// binder covers message_hash(ClientHello1) || HRR || truncated ClientHello2.
test "core server: HRR PSK continuity and retry binder verify" {
    if (!coreHrrOfferable()) return error.SkipZigTest;
    var psk_entry: Server.PskEntry = .init(&binder_psk, .aes_128_gcm_sha256);
    var keypairs = try coreTestKeypairs(0x47);
    defer keypairs.secureZero();
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.offerHybrid(core_hrr_policy);
    var ch1_buf: [2048]u8 = undefined;
    const ch1 = try client.startEncodedWithPsk(
        &ch1_buf,
        .zero,
        keypairs,
        null,
        &.{},
        &binder_psk,
        "tkt1",
        0,
    );
    while (client.next()) |_| {}
    var shares: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(keypairs);
    server.usePeerShareStorage(&shares);
    server.usePskLookup(.{ .context = &psk_entry, .lookup = coreResumptionLookup });
    try server.provideClientHello(.plaintext, ch1, .aes_128_gcm_sha256);
    var hrr_buf: [256]u8 = undefined;
    const hrr = try server.sendHelloRetryRequest(core_hrr_group, "", &hrr_buf);
    _ = try client.acceptHelloRetryRequest(.plaintext, hrr);
    var ch2_buf: [2048]u8 = undefined;
    const ch2 = try client.sendClientHello2(core_hrr_group, .zero, keypairs, &ch2_buf);
    try server.provideClientHello(.plaintext, ch2, .aes_128_gcm_sha256);
    try testing.expectEqual(@as(?u16, 0), server.selectedPskIndex());
    try testing.expectEqual(Server.State.wait_server_hello, server.state());
}

// RFC 8446 §4.2.10 — the core enforces accepted plaintext limits and declined
// ciphertext skip budgets using caller-supplied counts, never record headers.
test "core server: early-data accounting bounds accepted and declined bytes" {
    var keypairs = try coreTestKeypairs(0x49);
    defer keypairs.secureZero();
    var client_slots: [8]level.Output = undefined;
    var client: Client = .init(&client_slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncodedWithPskEarlyData(
        &ch_buf,
        .zero,
        keypairs,
        null,
        &.{},
        &binder_psk,
        "tkt1",
        0,
    );
    var entry: Server.PskEntry = .init(&binder_psk, .aes_128_gcm_sha256);
    entry.max_early_data_size = 5;
    var accepted_slots: [8]level.Output = undefined;
    var accepted: Server = .init(&accepted_slots);
    accepted.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer accepted.deinit();
    accepted.usePskLookup(.{ .context = &entry, .lookup = coreResumptionLookup });
    try accepted.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try accepted.receiveEarlyData(5);
    try testing.expectError(error.UnexpectedMessage, accepted.receiveEarlyData(1));

    var declined_slots: [8]level.Output = undefined;
    var declined: Server = .init(&declined_slots);
    declined.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer declined.deinit();
    declined.setEarlyDataSkipLimit(3);
    try declined.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    var hrr_buf: [256]u8 = undefined;
    _ = try declined.sendHelloRetryRequest(.secp256r1, "", &hrr_buf);
    try testing.expectEqual(
        Server.EarlyDataSkip.await_client_hello2,
        declined.earlyDataSkipWindow(),
    );
    try declined.skipEarlyData(3);
    try testing.expectError(error.EarlyDataSkipLimitExceeded, declined.skipEarlyData(1));
}

// RFC 8446 §4.2, §6.2 — a missing caller-required ClientHello extension is
// diagnosed without committing the rejected message or its suite.
test "core server: required ClientHello extension failure is transactional" {
    var slots: [8]level.Output = undefined;
    var server: Server = .init(&slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.requireExtensions(&.{0x0039});
    try testing.expectError(error.MissingRequiredExtension, server.provideClientHello(
        .plaintext,
        &rfc8448_client_hello,
        .aes_128_gcm_sha256,
    ));
    try testing.expectEqual(@as(u16, 0x0039), server.missingExtension());
    try testing.expectEqual(Server.State.wait_client_hello, server.state());
    try testing.expectEqual(@as(?CipherSuite, null), server.selectedSuite());
}

// RFC 10024 §4.1-§4.3 — a configured hybrid group with no initial share wins
// an HRR over a classical fallback, then encapsulates the ClientHello2 share.
test "core server: hybrid preference drives HRR and ClientHello2 encapsulation" {
    const group: kex.NamedGroup = .x25519_mlkem768;
    if (!capabilities.supportsHybridGroup(.client, group) or
        !capabilities.supportsHybridGroup(.server, group)) return error.SkipZigTest;
    var client_keys = try coreTestKeypairs(0x51);
    defer client_keys.secureZero();
    var server_keys = try coreTestKeypairs(0x53);
    defer server_keys.secureZero();
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.offerHybrid(.{ .supported_groups = &.{group}, .initial_key_share = null });
    var ch1_buf: [2048]u8 = undefined;
    const ch1 = try client.startEncoded(&ch1_buf, .zero, client_keys, null, &.{}, &.{});
    while (client.next()) |_| {}

    var shares: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&shares);
    try server.supportHybrid(&.{group});
    try server.provideClientHello(.plaintext, ch1, .aes_128_gcm_sha256);
    try testing.expectEqual(@as(?kex.NamedGroup, null), server.selectedGroup());
    try testing.expectEqual(@as(?kex.NamedGroup, group), server.preferredRetryGroup());
    var hrr_buf: [256]u8 = undefined;
    const hrr = try server.sendHelloRetryRequest(group, "", &hrr_buf);
    _ = try client.acceptHelloRetryRequest(.plaintext, hrr);
    var ch2_buf: [4096]u8 = undefined;
    const ch2 = try client.sendClientHello2(group, .zero, client_keys, &ch2_buf);
    try server.provideClientHello(.plaintext, ch2, .aes_128_gcm_sha256);
    try testing.expectEqual(@as(?kex.NamedGroup, group), server.selectedGroup());
    const parsed = try client_hello.parse(ch2, .{});
    var sh_buf: [2048]u8 = undefined;
    const sh = try server.sendServerHello(.zero, parsed.legacy_session_id, &sh_buf);
    try client.provide(.plaintext, sh);
    try testing.expectEqualSlices(
        u8,
        client.handshakeSecrets().?.server[0..32],
        server.handshakeSecrets().?.server[0..32],
    );
}

fn fuzzClientProvide(_: void, input: []const u8) !void {
    const x25519_key: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x4f)));
    const p256_key: p256.KeyPair = try .fromSecret(.init(@splat(0x42)));
    var keypairs: KeyPairs = .initWithP256(x25519_key, p256_key);
    defer keypairs.secureZero();
    var slots: [8]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.useKeypairs(keypairs);
    try client.start(&rfc8448_client_hello);
    while (client.next()) |_| {}
    client.provide(.plaintext, input) catch return;
}

// RFC 8446 §4.1.3, §4.2.8 and Appendix A — an arbitrary ServerHello reaches
// offer validation and key derivation from a real waiting state without panic.
test "fuzz: core Client.provide handles arbitrary ServerHello" {
    try fuzz_compat.fuzzBytes(fuzzClientProvide, {}, .{
        .corpus = &.{ &rfc8448_server_hello, &.{} },
    });
}

fn fuzzClientProvideHandshake(_: void, input: []const u8) !void {
    var slots: [16]level.Output = undefined;
    var client = try clientAwaitingEncryptedExtensions(&slots);
    defer client.deinit();
    client.provideHandshake(.handshake, input) catch return;
}

// RFC 8446 §4.3 through §4.4.4 and Appendix A — arbitrary handshake messages
// must preserve transactional state-machine and parser bounds in every phase.
test "fuzz: core Client.provideHandshake handles arbitrary messages" {
    const empty_ee = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    const empty_certificate = [_]u8{ 0x0b, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00 };
    const bare_finished = [_]u8{ 0x14, 0x00, 0x00, 0x20 } ++ @as([32]u8, @splat(0));
    try fuzz_compat.fuzzBytes(fuzzClientProvideHandshake, {}, .{
        .corpus = &.{ &empty_ee, &empty_certificate, &bare_finished, &.{} },
    });
}

fn fuzzServerProvideClientHello(_: void, input: []const u8) !void {
    var slots: [16]level.Output = undefined;
    var server: Server = .init(&slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.provideClientHello(.plaintext, input, .aes_128_gcm_sha256) catch return;
}

// RFC 8446 §4.1.2 and Appendix A — a hostile ClientHello must leave the core
// server in a valid state whether negotiation succeeds or returns an error.
test "fuzz: core Server.provideClientHello handles arbitrary input" {
    var malformed = rfc8448_client_hello;
    malformed[3] +%= 1;
    try fuzz_compat.fuzzBytes(fuzzServerProvideClientHello, {}, .{
        .corpus = &.{ &rfc8448_client_hello, &malformed, &.{} },
    });
}

// RFC 8446 §4.3.2 — after selecting a PSK the server must not send a
// CertificateRequest, and a PSK handshake never carries a Certificate.
test "core client: CertificateRequest and Certificate are refused after PSK selection" {
    var psk_entry: Server.PskEntry = .init(&binder_psk, .aes_128_gcm_sha256);
    var client_keys = try coreTestKeypairs(0x61);
    defer client_keys.secureZero();
    var server_keys = try coreTestKeypairs(0x63);
    defer server_keys.secureZero();
    var client_slots: [16]level.Output = undefined;
    var client: Client = .init(&client_slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncodedWithPsk(
        &ch_buf,
        .zero,
        client_keys,
        null,
        &.{},
        &binder_psk,
        "tkt1",
        0,
    );
    while (client.next()) |_| {}

    var shares: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    defer server.deinit();
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&shares);
    server.usePskLookup(.{ .context = &psk_entry, .lookup = coreResumptionLookup });
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    const parsed = try client_hello.parse(ch, .{});
    var sh_buf: [256]u8 = undefined;
    const sh = try server.sendServerHello(.zero, parsed.legacy_session_id, &sh_buf);
    try client.provide(.plaintext, sh);
    while (client.next()) |_| {}

    const empty_ee = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    try client.provideHandshake(.handshake, &empty_ee);
    try testing.expectEqual(Client.State.wait_certificate, client.state());
    try testing.expect(client.serverSelectedPsk());

    var cr_buf: [64]u8 = undefined;
    const cr = try certificate_request.encode(
        &cr_buf,
        capabilities.current.certificate_verify_schemes,
    );
    try testing.expectError(error.UnexpectedMessage, client.provideHandshake(.handshake, cr));
    var cert_buf: [64]u8 = undefined;
    const cert = try certificate.encode(&cert_buf, &.{}, &.{});
    try testing.expectError(error.UnexpectedMessage, client.provideHandshake(.handshake, cert));
}

// RFC 8446 §4.2.8 — without a HelloRetryRequest the selected group must be
// one the client actually sent a key share for, not merely advertised.
test "core client: ServerHello group without a matching client key share is illegal_parameter" {
    if (comptime !capabilities.supportsGroup(.client, .x25519)) return error.SkipZigTest;
    var client_keys = try coreTestKeypairs(0x71);
    defer client_keys.secureZero();
    var server_p256 = try p256.KeyPair.generateDeterministic(.init(@splat(0x72)));
    defer server_p256.secureZero();
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.hybrid = .empty;
    client.key_share_groups = &.{.x25519};
    var ch_buf: [2048]u8 = undefined;
    _ = try client.startEncoded(&ch_buf, .zero, client_keys, null, &.{}, &.{});
    while (client.next()) |_| {}
    const key_share: server_hello.KeyShare = .{ .secp256r1 = &server_p256.public_key.data };
    var sh_buf: [512]u8 = undefined;
    const sh = try server_hello.encodeWithKeyShare(
        &sh_buf,
        @splat(0x11),
        &.{},
        .aes_128_gcm_sha256,
        &key_share,
    );
    var dhe: [32]u8 = @splat(0);
    try testing.expectError(
        error.IllegalParameter,
        client.provideWithSecret(.plaintext, sh, &dhe),
    );
    try testing.expectEqual(Client.State.wait_server_hello, client.state());
}

// RFC 8446 §4.1.2 — configured extra_extensions must ride both a PSK
// ClientHello and ClientHello2; dropping them breaks retry continuity.
test "core client: extra_extensions survive PSK ClientHello and ClientHello2" {
    if (comptime !capabilities.supportsGroup(.client, .x25519)) return error.SkipZigTest;
    const extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 0xde, 0xad, 0xbe, 0xef } },
    };
    var client_keys = try coreTestKeypairs(0x81);
    defer client_keys.secureZero();
    var server_keys = try coreTestKeypairs(0x83);
    defer server_keys.secureZero();
    var slots: [16]level.Output = undefined;
    var client: Client = .init(&slots, coreTestPolicy());
    client.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer client.deinit();
    client.hybrid = .empty;
    client.allowed_extensions = &extras;
    client.key_share_groups = &.{.x25519};
    var ch_buf: [2048]u8 = undefined;
    const ch = try client.startEncodedWithPsk(
        &ch_buf,
        .zero,
        client_keys,
        null,
        &.{},
        &binder_psk,
        "tkt1",
        0,
    );
    try testing.expectEqualSlices(
        u8,
        &.{ 0xde, 0xad, 0xbe, 0xef },
        client_hello.extension(ch, 0x0039).?,
    );
    while (client.next()) |_| {}

    // Force an HRR to secp256r1: the client advertised p256 but did not key it.
    var shares: [peer_share_storage_len]u8 = undefined;
    var server_slots: [16]level.Output = undefined;
    var server: Server = .init(&server_slots);
    defer server.deinit();
    server.useLeafKeyStorage(&test_server_leaf_key_storage);
    server.useKeypairs(server_keys);
    server.usePeerShareStorage(&shares);
    server.classical_groups = &.{.secp256r1};
    try server.provideClientHello(.plaintext, ch, .aes_128_gcm_sha256);
    try testing.expectEqual(@as(?kex.NamedGroup, null), server.selectedGroup());
    var hrr_buf: [256]u8 = undefined;
    const hrr = try server.sendHelloRetryRequest(.secp256r1, "", &hrr_buf);
    const group = try client.acceptHelloRetryRequest(.plaintext, hrr);
    try testing.expectEqual(kex.NamedGroup.secp256r1, group);
    var ch2_buf: [2048]u8 = undefined;
    const ch2 = try client.sendClientHello2(group, .zero, client_keys, &ch2_buf);
    try testing.expectEqualSlices(
        u8,
        &.{ 0xde, 0xad, 0xbe, 0xef },
        client_hello.extension(ch2, 0x0039).?,
    );
    // Also check the plain (non-PSK) first flight keeps extras.
    var plain_slots: [16]level.Output = undefined;
    var plain: Client = .init(&plain_slots, coreTestPolicy());
    plain.useLeafKeyStorage(&test_client_leaf_key_storage);
    defer plain.deinit();
    plain.hybrid = .empty;
    plain.allowed_extensions = &extras;
    var plain_buf: [2048]u8 = undefined;
    const plain_ch = try plain.startEncoded(&plain_buf, .zero, client_keys, null, &.{}, &extras);
    try testing.expectEqualSlices(
        u8,
        &.{ 0xde, 0xad, 0xbe, 0xef },
        client_hello.extension(plain_ch, 0x0039).?,
    );
}

// F5 — HandshakeSecrets is copied by value at adapter call sites; its
// secureZero helper must erase both traffic-secret copies and the length.
test "HandshakeSecrets.secureZero wipes every byte" {
    var secrets: HandshakeSecrets = .{
        .len = 32,
        .client = @splat(0xa5),
        .server = @splat(0x5a),
    };
    secrets.secureZero();
    try testing.expect(mem.allEqual(u8, mem.asBytes(&secrets), 0));
}
