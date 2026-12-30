//! TLS 1.3 server record adapter over `handshake_core.Server`.
//!
//! The core owns negotiation, the transcript, and the key schedule. This file
//! owns record framing, caller-owned reassembly, and backend record layers.
//! No allocations and no I/O. RFC 8446 §4, §5, and Appendix A.

const std = @import("std");
const ascii = std.ascii;
const crypto = std.crypto;
const assert = std.debug.assert;
const mem = std.mem;

const stdx = @import("stdx");
const buffer = stdx.buffer;

const aead = @import("aead.zig");
const alert = @import("alert.zig");
const alpn = @import("alpn.zig");
const capabilities = @import("capabilities.zig");
const certificate = @import("certificate.zig");
const Certificate = @import("certificate_parser.zig");
const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const client_hello = @import("client_hello.zig");
const encrypted_extensions = @import("encrypted_extensions.zig");
const EstablishedSession = @import("EstablishedSession.zig");
const extension_type = @import("extension_type.zig");
const frame = @import("frame.zig");
const handshake = @import("handshake.zig");
const handshake_core = @import("handshake_core.zig");
const CoreError = handshake_core.Error;
const Core = handshake_core.Server;
const handshake_key_pairs = @import("handshake_key_pairs.zig");
const hkdf = @import("hkdf.zig");
const hybrid_kex = @import("hybrid_kex.zig");
const NamedGroup = @import("kex.zig").NamedGroup;
const level = @import("level.zig");
const NewSessionTicket = @import("NewSessionTicket.zig");
const PendingWrite = @import("pending_write.zig").PendingWrite;
const Random = @import("random.zig").Random;
const RecordLayer = @import("RecordLayer.zig");
const signature = @import("signature.zig");
const Suite = @import("suite_state.zig").Suite;
const traffic_secrets = @import("traffic_secrets.zig");

const HandshakeBuffer = buffer.Slice(u8);
const HandshakeReader = handshake.Reader;
const HandshakeType = handshake.Type;

const ServerHandshake = @This();

pub const max_out_len = frame.max_wire_record_len;
pub const OutBuffer = frame.OutBuffer;
/// Caller-owned storage for a verified client leaf public key between
/// Certificate and CertificateVerify. Only mTLS servers (`client_auth != .none`)
/// need to bind at least this many bytes.
pub const leaf_key_storage_len = handshake_core.leaf_key_storage_len;
/// RFC 8449 §4 permits 63 content bytes per record, so a maximum-sized flight
/// needs one record per 63 plaintext bytes in the worst case.
pub const max_fragmented_flight_out_len: usize = frame.max_plaintext_len +
    (std.math.divCeil(usize, frame.max_plaintext_len, 63) catch unreachable) * RecordLayer.overhead;
/// Largest response emitted while `wait_ch` still holds a ClientHello:
/// a ServerHello record with a maximum-size KEM key_share (RFC 10024 §4),
/// a 32-byte legacy_session_id echo, optional pre_shared_key selection, and
/// the optional compatibility ChangeCipherSpec (RFC 8446 §4.1.3, §4.2.8,
/// §4.2.11, Appendix D.4). A shared buffer places this response after the
/// ClientHello reassembly region because the handler reads the ClientHello
/// while writing the response.
pub const max_server_hello_out_len: usize = frame.header_len +
    4 + 2 + 32 + 1 + 32 + 2 + 1 + 2 +
    (4 + 2 + 2 + hybrid_kex.max_server_share_len) +
    (4 + 2) +
    (4 + 2) +
    compatibility_ccs_len;
/// Prepared flights stage handshake plaintext in the record payload and encrypt
/// it in place, so the caller needs only one buffer.
pub const FlightBuffer = buffer.Array(u8, max_fragmented_flight_out_len);
pub const KeyUpdateRequest = handshake.KeyUpdateRequest;
pub const KeyPairs = handshake_key_pairs.KeyPairs;
pub const SignError = signature.SignError;
pub const Signer = signature.Signer;
pub const PskEntry = Core.PskEntry;
pub const PskQuery = Core.PskQuery;
pub const PskLookup = Core.PskLookup;
pub const SelectedPsk = Core.SelectedPsk;
pub const ClientAuthPolicy = Core.ClientAuthPolicy;
pub const EarlyDataSkip = Core.EarlyDataSkip;
pub const Credentials = handshake_core.Credentials;
pub const CredentialError = certificate.ChainSignatureSchemesError;
pub const Event = handshake.Event;
pub const ReceiveEvent = handshake.ReceiveEvent;
pub const KeyUpdateEvent = handshake.KeyUpdateEvent;
pub const SendError = handshake.SendError;
pub const ReceiveError = handshake.ReceiveError;
pub const AlertError = handshake.AlertError;

const default_supported_suites = capabilities.current.cipher_suites;
const default_early_data_skip_limit: u32 = frame.max_ciphertext_len;
const compatibility_ccs_len = frame.header_len + 1;
const handshake_header_len = 4;
const max_new_session_tickets = handshake.max_post_handshake_new_session_tickets;
pub const max_ticket_identity_len = 256;
pub const ch_reassembly_buffer_size = handshake_header_len + 2 * frame.max_plaintext_len;
pub const Storage = buffer.Array(u8, ch_reassembly_buffer_size);

/// Inline fallback for a fragmented client flight when no reassembly storage
/// was supplied. An empty client `Certificate` (RFC 8446 §4.4.2: 4-byte
/// handshake header, 1-byte context length, 3-byte list length = 8 bytes)
/// plus a SHA-384 `Finished` (§4.4.4: 4-byte header + 48-byte verify_data =
/// 52 bytes) is 60 bytes, within 64. `EndOfEarlyData` (§4.5) is handled under
/// `early_rx` before this buffer.
const finished_fallback_capacity = 64;
const FinishedFallbackBuffer = buffer.Array(u8, finished_fallback_capacity);
const KeyUpdateFragmentBuffer = buffer.Array(u8, handshake.key_update_total_len);

pub const ServerNameCredential = struct {
    server_name: []const u8,
    credentials: Credentials,
};

/// RFC 6066 HostName matches ignore ASCII case as DNS names do (RFC 1035 §2.3.3).
/// The fallback also serves clients that omit SNI; null leaves certificate authentication
/// unavailable unless the handshake selects a PSK.
pub const ServerNameCredentials = struct {
    entries: []const ServerNameCredential,
    fallback: ?Credentials = null,
};

/// Server credentials are configuration, not mutable handshake state. Candidate
/// order is server preference; the core intersects each retained scheme bitset
/// with the offer without parsing certificate DER.
pub const ConfiguredCredentials = union(enum) {
    none,
    single: Credentials,
    candidates: []const Credentials,
    by_server_name: ServerNameCredentials,

    pub fn validate(self: *const ConfiguredCredentials) CredentialError!void {
        switch (self.*) {
            .none, .single, .by_server_name => {},
            .candidates => |candidates| {
                if (candidates.len == 0) return error.EmptyCertificateChain;
            },
        }
    }
};

pub const ClassicalPolicyError = error{
    InvalidClassicalPolicy,
    ClassicalGroupUnavailable,
    MissingP384KeyPair,
};

/// Listener-wide policy borrowed by each connection.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const ServerConfig = struct {
    pub const ValidationError = capabilities.HybridPolicyError ||
        capabilities.KemPolicyError || ClassicalPolicyError ||
        error{ NoKeyExchangeGroups, InvalidRecordSizeLimit } || CredentialError;

    supported_suites: []const CipherSuite = default_supported_suites,
    alpn_protocols: alpn.Protocols = &.{},
    credentials: ConfiguredCredentials = .none,
    client_auth: ClientAuthPolicy = .none,
    client_auth_bundle: ?*const crypto.Certificate.Bundle = null,
    insecure_no_client_chain_anchor: bool = false,
    /// Client certificate identity mode. `.leaf_fingerprint` needs no CA
    /// bundle and leaves fingerprint authorization to the application.
    client_certificate_identity: certificate.IdentityPolicy = .certificate_authority,
    client_auth_now_sec: i64 = 0,
    psk_lookup: ?PskLookup = null,
    /// draft-ietf-tls-mlkem §4 standalone groups accepted before every hybrid.
    /// Empty by default so enabling a new PQ family is always an explicit
    /// listener policy choice. Each group must be supported by the build.
    kem_groups: []const NamedGroup = &.{},
    /// RFC 10024 hybrid groups accepted, in server preference order.
    /// Defaults to both ML-KEM-768 hybrids, which need no extra keypair;
    /// `secp384r1_mlkem1024` requires a P-384 keypair and stays opt-in.
    /// `&.{}` serves classical key exchange only. A non-empty list does not
    /// refuse classical clients; set `classical_groups = &.{}` to require a
    /// hybrid group, the server analogue of `HybridPolicy.classical_fallback = .reject`.
    hybrid_groups: []const NamedGroup = capabilities.recommended_server_groups,
    /// Classical groups accepted, in server preference order, after
    /// `kem_groups` and `hybrid_groups`. Null accepts the build default (X25519, P-256, and
    /// P-384), filtered by the build and available key material. An explicit
    /// list replaces the whole set and is never padded with defaults. `&.{}`
    /// refuses classical key exchange, but a handshake still needs a group from
    /// one of the three lists. A group absent from all is never selected or requested.
    classical_groups: ?[]const NamedGroup = null,
    early_data_skip_limit: u32 = default_early_data_skip_limit,
    /// RFC 8449 §4 — the TLSInnerPlaintext limit advertised to offering clients.
    record_size_limit: ?u16 = null,

    pub fn validate(self: *const ServerConfig, keypairs: *const KeyPairs) ValidationError!void {
        if (self.kem_groups.len == 0 and self.hybrid_groups.len == 0) {
            if (self.classical_groups) |groups| {
                if (groups.len == 0) return error.NoKeyExchangeGroups;
            }
        }
        if (self.record_size_limit) |limit| {
            if (limit < 64) return error.InvalidRecordSizeLimit;
            if (limit > frame.max_plaintext_len + 1) return error.InvalidRecordSizeLimit;
        }
        try capabilities.validateKemGroups(.server, self.kem_groups);
        try validateHybridPolicy(self.hybrid_groups, keypairs);
        if (self.classical_groups) |groups| try validateClassicalPolicy(groups, keypairs);
        try self.credentials.validate();
    }
};

/// Per-connection randomness, key material, and caller-owned storage.
// ast-grep-ignore: public-struct-field-default -- optional caller-owned buffers
pub const Config = struct {
    keypairs: KeyPairs,
    random: Random,
    /// Caller storage for fragmented handshake messages: a ClientHello spanning
    /// records in `wait_ch`, then the client flight in `wait_client_finished`.
    /// The two phases never overlap.
    reassembly: ?[]u8 = null,
    client_cert_buffer: ?[]u8 = null,
    /// Caller-owned storage for the verified client leaf public key between
    /// Certificate and CertificateVerify. Required when `ServerConfig.client_auth`
    /// is `.optional` or `.required`; `client_auth == .none` never reads it.
    leaf_key_storage: ?[]u8 = null,
    extra_extensions: []const extension_type.ExtraExtension = &.{},
    required_extensions: []const u16 = &.{},
    peer_extensions: ?*encrypted_extensions.ExtensionSink = null,
    traffic_secrets: ?*traffic_secrets.TrafficSecrets = null,
};

pub const ConfigError = ServerConfig.ValidationError;

/// Storage whose address becomes stable only after an enclosing wrapper is pinned.
pub const StorageBinding = struct {
    reassembly: ?[]u8 = null,
    leaf_key_storage: ?[]u8 = null,
    client_certificate: ?[]u8 = null,
    traffic_secrets: ?*traffic_secrets.TrafficSecrets = null,
};

pub const State = enum {
    wait_ch,
    wait_client_finished,
    connected,
    extracted,
};

const Lifecycle = enum {
    active,
    extracted,
};

const TicketNonceState = union(enum) {
    next: u8,
    prepared: u8,
};

const TxOwner = enum {
    userspace,
    kernel,
};

core: Core,
random: Random,
supported_suites: []const CipherSuite,
server_credentials: ConfiguredCredentials,
lifecycle: Lifecycle,
rx: RecordLayer.Rx,
tx: RecordLayer.Tx,
early_rx: ?RecordLayer.Rx,
pending_write: PendingWrite,
ticket_nonce_state: TicketNonceState,
tx_owner: TxOwner,
last_peer_alert: ?alert.Alert,
/// `supported_groups` from the last ClientHello that parsed (RFC 8446
/// §4.2.7), kept outside `core` because a refused ClientHello rolls
/// the core back to `wait_ch` (#261).
peer_offered_groups: client_hello.SupportedGroups,
post_handshake_count: u8,
key_update_obligation: handshake.KeyUpdateObligation,
ch_buf: HandshakeBuffer,
ch_expected: u32,
fin_fallback: FinishedFallbackBuffer,
ku_frag: KeyUpdateFragmentBuffer,

pub fn init(server_config: ServerConfig, config: Config) ServerHandshake {
    var client_cert_policy: certificate.Policy = .init;
    client_cert_policy.bundle = server_config.client_auth_bundle;
    client_cert_policy.insecure_no_chain_anchor = server_config.insecure_no_client_chain_anchor;
    client_cert_policy.identity = server_config.client_certificate_identity;
    client_cert_policy.now_sec = server_config.client_auth_now_sec;
    client_cert_policy.leaf_usage = .client_auth;

    var core: Core = .init(&.{});
    core.keypairs = config.keypairs;
    core.alpn = server_config.alpn_protocols;
    core.kem_groups = server_config.kem_groups;
    core.hybrid_groups = server_config.hybrid_groups;
    core.classical_groups = server_config.classical_groups;
    core.early_data_skip_limit = server_config.early_data_skip_limit;
    core.psk_lookup = server_config.psk_lookup;
    core.client_auth = .{
        .policy = server_config.client_auth,
        .verification = client_cert_policy,
        .certificate_storage = if (config.client_cert_buffer) |buf| .init(buf) else .empty,
    };
    core.send_extensions = config.extra_extensions;
    core.advertised_record_size_limit = server_config.record_size_limit;
    core.required_extensions = config.required_extensions;
    core.extension_sink = config.peer_extensions;
    if (config.leaf_key_storage) |buf| core.useLeafKeyStorage(buf);
    if (config.traffic_secrets) |storage| {
        storage.* = .init();
        core.traffic_secret_storage = storage;
    }
    return .{
        .core = core,
        .random = config.random,
        .supported_suites = server_config.supported_suites,
        .server_credentials = server_config.credentials,
        .lifecycle = .active,
        .rx = undefined,
        .tx = undefined,
        .early_rx = null,
        .pending_write = .idle,
        .ticket_nonce_state = .{ .next = 0 },
        .tx_owner = .userspace,
        .last_peer_alert = null,
        .peer_offered_groups = .empty,
        .post_handshake_count = 0,
        .key_update_obligation = .none,
        .ch_buf = if (config.reassembly) |buf| .init(buf) else .empty,
        .ch_expected = 0,
        .fin_fallback = .{ .buffer = undefined, .len = 0 },
        .ku_frag = .{ .buffer = undefined, .len = 0 },
    };
}

/// Bind lent storage after a self-referential wrapper reaches its final address.
pub fn bindStorage(self: *ServerHandshake, storage: StorageBinding) void {
    assert(self.state() == .wait_ch);
    if (storage.reassembly) |buf| {
        assert(self.ch_buf.len == 0);
        self.ch_buf = .init(buf);
    }
    if (storage.leaf_key_storage) |buf| self.core.useLeafKeyStorage(buf);
    if (storage.client_certificate) |buf| {
        assert(self.core.client_auth.certificate_storage.buffer.len == 0);
        self.core.client_auth.certificate_storage = .init(buf);
    }
    if (storage.traffic_secrets) |secrets| self.core.useTrafficSecretStorage(secrets);
}

pub fn deinit(self: *ServerHandshake) void {
    if (self.lifecycle == .active and self.recordLayersInstalled()) {
        self.rx.deinit();
        self.tx.deinit();
    }
    if (self.early_rx) |*early| early.deinit();
    self.core.deinit();
    self.fin_fallback.secureClear();
    if (self.ch_buf.len != 0) {
        crypto.secureZero(u8, self.ch_buf.slice());
        self.ch_buf.clear();
    }
    self.ku_frag.secureZero();
    self.* = undefined;
}

fn recordLayersInstalled(self: *const ServerHandshake) bool {
    return switch (self.core.state()) {
        .wait_client_hello, .wait_client_hello2, .wait_server_hello => false,
        else => true,
    };
}

pub fn state(self: *const ServerHandshake) State {
    if (self.lifecycle == .extracted) return .extracted;
    return switch (self.core.state()) {
        .wait_client_hello, .wait_client_hello2, .wait_server_hello => .wait_ch,
        .connected => .connected,
        else => .wait_client_finished,
    };
}

pub fn isConnected(self: *const ServerHandshake) bool {
    return self.lifecycle == .active and self.core.isConnected();
}

pub fn isResumed(self: *const ServerHandshake) bool {
    assert(self.isConnected());
    return self.core.isResumed();
}

/// True when the connected handshake can still emit a NewSessionTicket over
/// userspace TX (client offered psk_dhe_ke and kTLS TX is not active).
pub fn canIssueTicket(self: *const ServerHandshake) bool {
    return self.isConnected() and
        self.tx_owner == .userspace and
        self.core.ticketCompatibility() == .psk_dhe_ke;
}

pub fn completeWrite(self: *ServerHandshake) void {
    self.pending_write.clear();
}

pub fn hasPendingWrite(self: *const ServerHandshake) bool {
    return self.pending_write.isPending();
}

pub fn hasPendingTicket(self: *const ServerHandshake) bool {
    return self.ticket_nonce_state == .prepared;
}

pub fn hasPendingKeyUpdateResponse(self: *const ServerHandshake) bool {
    return self.key_update_obligation == .response_owed;
}

pub fn needsServerFlight(self: *const ServerHandshake) bool {
    return self.lifecycle == .active and self.core.state() == .wait_flight;
}

/// Select a pre-validated generation after inspecting clientServerName(). The
/// handshake stays pinned; only its borrowed credential configuration changes.
pub fn setServerCredentials(
    self: *ServerHandshake,
    credentials: ConfiguredCredentials,
) CredentialError!void {
    assert(self.needsServerFlight());
    assert(!self.pending_write.isPending());
    try credentials.validate();
    self.server_credentials = credentials;
}

pub fn lastPeerAlert(self: *const ServerHandshake) ?alert.Alert {
    return self.last_peer_alert;
}

pub fn trafficSecrets(
    self: *const ServerHandshake,
) error{NotRetained}!*const traffic_secrets.TrafficSecrets {
    return self.core.trafficSecrets();
}

pub fn missingExtension(self: *const ServerHandshake) u16 {
    return self.core.missingExtension();
}

/// RFC 8446 §7.5 — derive regular exported keying material after connection.
pub fn exportKeyingMaterial(
    self: *const ServerHandshake,
    label: []const u8,
    context: ?[]const u8,
    out: []u8,
) hkdf.ExportError!void {
    if (!self.isConnected()) return error.NotConnected;
    return self.core.exportKeyingMaterial(label, context, out);
}

pub fn selectedAlpnProtocol(self: *const ServerHandshake) ?[]const u8 {
    return self.core.selectedAlpn();
}

pub fn cipherSuite(self: *const ServerHandshake) CipherSuite {
    assert(self.state() != .wait_ch);
    assert(self.state() != .extracted);
    return self.core.selectedSuite().?;
}

/// The key-exchange group the handshake settled on, or null before it has one.
/// A server that must not serve classical key exchange checks this against
/// `capabilities.hybrid_groups` and closes the connection otherwise.
pub fn negotiatedGroup(self: *const ServerHandshake) ?NamedGroup {
    return self.core.negotiatedGroup();
}

/// Whether the last ClientHello that parsed advertised `group` in
/// `supported_groups` (RFC 8446 §4.2.7); false before one parses.
///
/// Unlike `negotiatedGroup`, this still answers after `acceptClientHello`
/// refused the ClientHello with `error.KeyExchangePolicyRejected`: the core
/// rolls back to `wait_ch` on a refusal, so the offer is retained here and a
/// later ClientHello replaces it. A group this build does not know answers
/// false.
pub fn peerOfferedGroup(self: *const ServerHandshake, group: NamedGroup) bool {
    return self.peer_offered_groups.contains(group);
}

pub fn clientServerName(self: *const ServerHandshake) ?[]const u8 {
    return self.core.clientServerName();
}

pub fn clientCertificateDer(self: *const ServerHandshake) ?[]const u8 {
    return self.core.clientCertificateDer();
}

/// The authenticated client leaf DER in caller-owned storage. Null before
/// connection, after an empty optional Certificate, after PSK authentication,
/// and when no certificate buffer was bound. The fingerprint accessor still
/// identifies the client without retained DER.
pub fn peerLeafDer(self: *const ServerHandshake) ?[]const u8 {
    return self.core.peerLeafDer();
}

/// SHA-256 of the authenticated client leaf DER. Null before connection,
/// after an empty optional client Certificate, and after PSK authentication.
/// The application authorizes this identity.
pub fn clientCertificateFingerprint(self: *const ServerHandshake) ?certificate.Fingerprint {
    return self.core.clientCertificateFingerprint();
}

pub fn clientCertificate(self: *const ServerHandshake) ?Certificate.Parsed {
    const der = self.clientCertificateDer() orelse return null;
    const cert: Certificate = .{ .buffer = der, .index = 0 };
    return cert.parse() catch return null;
}

pub fn extractEstablished(self: *ServerHandshake) EstablishedSession {
    assert(self.isConnected());
    assert(self.tx_owner == .userspace);
    assert(self.early_rx == null);
    assert(!self.hasPendingTicket());
    const group = self.negotiatedGroup().?;
    var app_secrets = self.core.suite.appSecrets();
    defer app_secrets.secureZero();
    var established: EstablishedSession = .init(
        self.rx,
        self.tx,
        app_secrets,
        group,
    );
    // EstablishedSession cannot issue NewSessionTickets and does not keep the
    // handshake transcript, resumption master secret, ephemeral keypairs, or
    // early traffic secret. Wipe every one of them from the consumed core.
    self.core.wipeEphemeralKeypairs();
    self.core.wipeEarlySecret();
    self.core.suite.secureZero();
    established.ku_frag = self.ku_frag;
    established.post_handshake_count = self.post_handshake_count;
    established.last_peer_alert = self.last_peer_alert;
    established.key_update_obligation = self.key_update_obligation;
    established.pending_write = self.pending_write;
    self.rx.secureZeroMovedFrom();
    self.tx.secureZeroMovedFrom();
    self.lifecycle = .extracted;
    return established;
}

pub const TicketPsk = struct {
    psk: buffer.Array(u8, 48),
    cipher_suite: CipherSuite,
    ticket_nonce: [1]u8,

    pub fn init(cipher_suite: CipherSuite, ticket_nonce: [1]u8) TicketPsk {
        return .{ .psk = .empty, .cipher_suite = cipher_suite, .ticket_nonce = ticket_nonce };
    }

    pub fn secureZero(self: *TicketPsk) void {
        crypto.secureZero(u8, mem.asBytes(self));
    }
};

pub const TicketParams = struct {
    ticket_lifetime: u32,
    ticket_age_add: u32,
    ticket: []const u8,
    /// RFC 8446 §4.2.10 — absent keeps early data disabled for this ticket.
    max_early_data_size: ?u32 = null,
};

pub const PrepareTicketError = error{
    NoResumptionSecret,
    IncompatiblePskModes,
    PendingTicket,
    TooManyNewSessionTickets,
    KtlsTxActive,
};

pub fn deriveTicketPsk(self: *ServerHandshake) PrepareTicketError!TicketPsk {
    assert(self.isConnected());
    if (self.tx_owner == .kernel) return error.KtlsTxActive;
    if (self.core.ticketCompatibility() != .psk_dhe_ke) return error.IncompatiblePskModes;
    const nonce = switch (self.ticket_nonce_state) {
        .next => |next| next,
        .prepared => return error.PendingTicket,
    };
    if (nonce >= max_new_session_tickets) return error.TooManyNewSessionTickets;

    var ticket: TicketPsk = .init(self.core.selectedSuite().?, .{nonce});
    var psk: [48]u8 = undefined;
    defer crypto.secureZero(u8, &psk);
    const derived = self.core.resumptionPsk(&ticket.ticket_nonce, &psk) catch
        return error.NoResumptionSecret;
    ticket.psk.appendSliceAssumeCapacity(derived);
    self.ticket_nonce_state = .{ .prepared = nonce };
    return ticket;
}

pub fn discardTicketPsk(self: *ServerHandshake, ticket: *TicketPsk) error{InvalidTicketPsk}!void {
    const nonce = switch (self.ticket_nonce_state) {
        .prepared => |prepared| prepared,
        .next => return error.InvalidTicketPsk,
    };
    if (ticket.ticket_nonce[0] != nonce) return error.InvalidTicketPsk;
    self.ticket_nonce_state = .{ .next = nonce + 1 };
    ticket.secureZero();
}

pub const TicketSendError = SendError || NewSessionTicket.EncodeError || error{
    InvalidTicketPsk,
    IncompatiblePskModes,
    KtlsTxActive,
};

pub fn sendNewSessionTicket(
    self: *ServerHandshake,
    prepared: *const TicketPsk,
    params: TicketParams,
    out: []u8,
) TicketSendError![]const u8 {
    assert(self.isConnected());
    if (self.tx_owner == .kernel) return error.KtlsTxActive;
    if (self.core.ticketCompatibility() != .psk_dhe_ke) return error.IncompatiblePskModes;
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.key_update_obligation == .response_owed) return error.PendingKeyUpdateResponse;
    const nonce = switch (self.ticket_nonce_state) {
        .prepared => |ticket_nonce| ticket_nonce,
        .next => return error.InvalidTicketPsk,
    };
    if (prepared.ticket_nonce[0] != nonce) return error.InvalidTicketPsk;
    if (params.ticket.len > max_ticket_identity_len) return error.TicketTooLong;
    if (out.len < RecordLayer.overhead) return error.BufferTooShort;
    const capacity = out.len - RecordLayer.overhead;
    const msg = try NewSessionTicket.encode(out[frame.header_len..][0..capacity], .{
        .ticket_lifetime = params.ticket_lifetime,
        .ticket_age_add = params.ticket_age_add,
        .ticket_nonce = &prepared.ticket_nonce,
        .ticket = params.ticket,
        .max_early_data_size = params.max_early_data_size,
    });
    const record = try self.tx.encryptPrepared(.handshake, msg.len, out);
    self.ticket_nonce_state = .{ .next = nonce + 1 };
    self.pending_write.mark();
    return record;
}

pub const AcceptError = frame.ParseError || client_hello.ParseError || CoreError ||
    ClassicalPolicyError || error{
    IncompleteRecord,
    UnexpectedRecord,
    /// The ClientHello offered no group this server's `hybrid_groups` or
    /// `classical_groups` accepts. Nothing was written to `out` and the engine
    /// remains in `wait_ch`, so the connection must be aborted: the engine will
    /// accept another ClientHello on it.
    KeyExchangePolicyRejected,
};

pub const FlightError = CoreError || RecordLayer.EncryptError || error{PendingWrite};
pub const ClientFinishedError = CoreError || RecordLayer.DecryptError || frame.ParseError ||
    error{ UnexpectedRecord, UnsupportedClientCertificate };
pub const HandleError = AcceptError || FlightError || ClientFinishedError ||
    ReceiveError || SendError || alert.ParseError || error{PendingWrite};
pub const KtlsTxTransferError = error{ PendingWrite, PendingKeyUpdateResponse, PendingTicket };

fn makeRxRecordLayerLimited(
    suite: CipherSuite,
    bytes: []const u8,
    inner_limit: u16,
) aead.Error!RecordLayer.Rx {
    assert(inner_limit >= 64);
    assert(inner_limit <= frame.max_plaintext_len + 1);
    switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
            const H = hkdf.HkdfSha256;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeRxRecordLayer(suite, secret);
            layer.inner_limit = inner_limit;
            return layer;
        },
        .aes_256_gcm_sha384 => {
            const H = hkdf.HkdfSha384;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeRxRecordLayer(suite, secret);
            layer.inner_limit = inner_limit;
            return layer;
        },
    }
}

fn makeTxRecordLayerLimited(
    suite: CipherSuite,
    bytes: []const u8,
    inner_limit: u16,
) aead.Error!RecordLayer.Tx {
    assert(inner_limit >= 64);
    assert(inner_limit <= frame.max_plaintext_len + 1);
    switch (suite) {
        .aes_128_gcm_sha256, .chacha20_poly1305_sha256 => {
            const H = hkdf.HkdfSha256;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeTxRecordLayer(suite, secret);
            layer.inner_limit = inner_limit;
            return layer;
        },
        .aes_256_gcm_sha384 => {
            const H = hkdf.HkdfSha384;
            var secret: H.TrafficSecret = .init(bytes[0..H.prk_len].*);
            defer secret.secureZero();
            var layer = try H.makeTxRecordLayer(suite, secret);
            layer.inner_limit = inner_limit;
            return layer;
        },
    }
}

const RecordLayers = struct { rx: RecordLayer.Rx, tx: RecordLayer.Tx };

fn makeHandshakeLayersForSuite(
    suite: CipherSuite,
    secrets: *const handshake_core.HandshakeSecrets,
    rx_limit: u16,
    tx_limit: u16,
) aead.Error!RecordLayers {
    var rx = try makeRxRecordLayerLimited(suite, secrets.client[0..secrets.len], rx_limit);
    errdefer rx.deinit();
    const tx = try makeTxRecordLayerLimited(suite, secrets.server[0..secrets.len], tx_limit);
    return .{ .rx = rx, .tx = tx };
}

fn discardCoreOutputs(self: *ServerHandshake) void {
    while (self.core.next()) |_| {}
    self.core.queue = .init(&.{});
}

fn drainCoreMessageBytes(self: *ServerHandshake) u32 {
    var len: u32 = 0;
    while (self.core.next()) |output| switch (output) {
        .message => |msg| len += @intCast(msg.bytes.len),
        else => {},
    };
    self.core.queue = .init(&.{});
    return len;
}

fn chooseSuite(self: *const ServerHandshake, ch: client_hello.Parsed) ?CipherSuite {
    for (self.supported_suites) |suite| {
        if (capabilities.supportsCipherSuite(suite) and ch.offersSuite(suite)) return suite;
    }
    return null;
}

fn validateHybridPolicy(
    groups: []const NamedGroup,
    keypairs: *const KeyPairs,
) (capabilities.HybridPolicyError || error{MissingP384KeyPair})!void {
    try capabilities.validateHybridGroups(.server, groups);
    if (capabilities.requiresP384(groups) and keypairs.p384 == null)
        return error.MissingP384KeyPair;
}

fn validateClassicalPolicy(
    groups: []const NamedGroup,
    keypairs: *const KeyPairs,
) ClassicalPolicyError!void {
    for (groups, 0..) |group, index| {
        switch (group) {
            .x25519, .secp256r1, .secp384r1 => {},
            else => return error.InvalidClassicalPolicy,
        }
        if (mem.findScalar(NamedGroup, groups[0..index], group) != null)
            return error.InvalidClassicalPolicy;
        if (!capabilities.supportsGroup(.server, group))
            return error.ClassicalGroupUnavailable;
    }
    if (mem.findScalar(NamedGroup, groups, .secp384r1) != null and keypairs.p384 == null)
        return error.MissingP384KeyPair;
}

/// `error.KeyExchangePolicyRejected` means the peer offered only groups excluded
/// by this server's policy; its contract above requires aborting the connection.
pub fn acceptClientHello(
    self: *ServerHandshake,
    record: []const u8,
    out: []u8,
) AcceptError![]const u8 {
    assert(self.state() == .wait_ch);
    assert(self.ch_buf.len == 0);
    const hdr = try frame.parseHeader(record);
    if (hdr.content_type != .handshake) return error.UnexpectedRecord;
    if (record.len < frame.header_len + hdr.length()) return error.IncompleteRecord;
    return self.processClientHelloMessage(record[frame.header_len..][0..hdr.length()], out);
}

fn processClientHelloMessage(
    self: *ServerHandshake,
    msg: []const u8,
    out: []u8,
) AcceptError![]const u8 {
    assert(self.state() == .wait_ch);
    if (out.len < frame.header_len) return error.BufferTooShort;
    const parsed = try client_hello.parse(msg, .{});
    // Recorded before anything below can refuse the offer: a policy refusal is
    // the case `peerOfferedGroup` exists to answer (#261). A message that
    // does not parse never replaces the previous offer.
    self.peer_offered_groups = parsed.groups;
    try capabilities.validateKemGroups(.server, self.core.kem_groups);
    try validateHybridPolicy(self.core.hybrid_groups, &self.core.keypairs.?);
    if (self.core.classical_groups) |groups|
        try validateClassicalPolicy(groups, &self.core.keypairs.?);
    const suite = if (self.core.state() == .wait_client_hello2)
        self.core.selectedSuite().?
    else
        self.chooseSuite(parsed) orelse return error.UnsupportedCipherSuite;

    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var slots: [16]level.Output = undefined;
    var shares: [handshake_core.peer_share_storage_len]u8 = undefined;
    staged.core.queue = .init(&slots);
    staged.core.peer_share_storage = &shares;
    errdefer if (staged.early_rx) |*early| {
        if (self.early_rx == null) early.deinit();
    };
    staged.core.provideClientHello(.plaintext, msg, suite) catch |err| {
        if (err == error.MissingRequiredExtension)
            self.core.missing_extension = staged.core.missing_extension;
        return err;
    };
    const record = if (staged.core.selectedGroup() != null)
        try staged.encodeServerHello(parsed, self.core.state() == .wait_client_hello2, out)
    else
        try staged.encodeHelloRetryRequest(parsed, out);
    staged.core.peer_share_storage = &.{};
    staged.discardCoreOutputs();
    self.* = staged;
    return record;
}

fn encodeServerHello(
    self: *ServerHandshake,
    parsed: client_hello.Parsed,
    was_retry: bool,
    out: []u8,
) AcceptError![]const u8 {
    // Build the early receive layer before ServerHello commits. The core keeps
    // the early secret until EndOfEarlyData, but the layer must exist now so
    // accepted early records have a receive key.
    if (self.early_rx == null) {
        if (self.core.earlySecret()) |secret| {
            self.early_rx = try makeRxRecordLayerLimited(
                self.core.selectedSuite().?,
                secret,
                // RFC 8449 §4 keeps early data in the resumption handshake's
                // epoch; this handshake's EE advertisement cannot shrink it.
                frame.max_plaintext_len + 1,
            );
        }
    }
    const msg = try self.core.sendServerHello(
        self.random,
        parsed.legacy_session_id,
        out[frame.header_len..],
    );
    const header: frame.Header = .init(.handshake, @intCast(msg.len));
    header.write(out[0..frame.header_len]);
    var out_len: u32 = @intCast(frame.header_len + msg.len);
    if (parsed.legacy_session_id.len != 0 and !was_retry)
        out_len += try appendCompatibilityChangeCipherSpec(out[out_len..]);
    const default_limit: u16 = frame.max_plaintext_len + 1;
    const client_limit = parsed.record_size_limit;
    const rx_limit = if (client_limit != null)
        self.core.advertised_record_size_limit orelse default_limit
    else
        default_limit;
    const tx_limit = @min(client_limit orelse default_limit, default_limit);
    var secrets = self.core.handshakeSecrets().?;
    defer secrets.secureZero();
    const layers = try makeHandshakeLayersForSuite(
        self.core.selectedSuite().?,
        &secrets,
        rx_limit,
        tx_limit,
    );
    self.rx = layers.rx;
    self.tx = layers.tx;
    return out[0..out_len];
}

fn encodeHelloRetryRequest(
    self: *ServerHandshake,
    parsed: client_hello.Parsed,
    out: []u8,
) AcceptError![]const u8 {
    const group = self.core.preferredRetryGroup() orelse
        return self.core.keyExchangeRejection();
    const msg = try self.core.sendHelloRetryRequest(
        group,
        parsed.legacy_session_id,
        out[frame.header_len..],
    );
    const header: frame.Header = .init(.handshake, @intCast(msg.len));
    header.write(out[0..frame.header_len]);
    var out_len: u32 = @intCast(frame.header_len + msg.len);
    if (parsed.legacy_session_id.len != 0)
        out_len += try appendCompatibilityChangeCipherSpec(out[out_len..]);
    return out[0..out_len];
}

fn appendCompatibilityChangeCipherSpec(out: []u8) error{BufferTooShort}!u32 {
    if (out.len < compatibility_ccs_len) return error.BufferTooShort;
    const header: frame.Header = .init(.change_cipher_spec, 1);
    header.write(out[0..frame.header_len]);
    out[frame.header_len] = 0x01;
    return compatibility_ccs_len;
}

pub fn selectPsk(
    parsed: client_hello.Parsed,
    msg: []const u8,
    lookup: PskLookup,
    negotiated_suite: CipherSuite,
) error{
    InvalidExtensionLength,
    InvalidVectorLength,
    UnexpectedEof,
    InvalidPskBinder,
}!?struct {
    entry: PskEntry,
    identity_index: usize,
} {
    const selected = Core.selectPsk(
        parsed,
        msg,
        lookup,
        negotiated_suite,
    ) catch |err| switch (err) {
        error.InvalidExtensionLength => return error.InvalidExtensionLength,
        error.InvalidVectorLength => return error.InvalidVectorLength,
        error.UnexpectedEof => return error.UnexpectedEof,
        error.InvalidPskBinder => return error.InvalidPskBinder,
        else => unreachable,
    };
    return if (selected) |selection| .{
        .entry = selection.entry,
        .identity_index = selection.identity_index,
    } else null;
}

fn configuredCredentials(
    self: *const ServerHandshake,
) (CredentialError || error{NoCommonSignatureScheme})!?Credentials {
    if (self.core.selectedPsk() != null) return null;
    return switch (self.server_credentials) {
        .none => null,
        .single => |credentials| credentials,
        .candidates => |candidates| try self.core.selectCredentials(candidates),
        .by_server_name => |selection| self.credentialsForServerName(selection),
    };
}

fn credentialsForServerName(
    self: *const ServerHandshake,
    selection: ServerNameCredentials,
) ?Credentials {
    const server_name = self.clientServerName() orelse return selection.fallback;
    for (selection.entries) |entry| {
        if (ascii.eqlIgnoreCase(server_name, entry.server_name)) return entry.credentials;
    }
    return selection.fallback;
}

pub fn sendServerFlight(self: *ServerHandshake, out: []u8) FlightError!?[]const u8 {
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (!self.needsServerFlight()) return null;
    if (out.len < frame.header_len) return error.BufferTooShort;

    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var slots: [16]level.Output = undefined;
    staged.core.queue = .init(&slots);
    const credentials = try staged.configuredCredentials();
    try staged.core.sendFlight(credentials, null, out[frame.header_len..]);
    const flight_len = staged.drainCoreMessageBytes();
    var secrets = staged.core.applicationSecrets().?;
    defer secrets.secureZero();
    var next_tx = try makeTxRecordLayerLimited(
        staged.core.selectedSuite().?,
        secrets.server[0..secrets.len],
        staged.tx.inner_limit,
    );
    errdefer next_tx.deinit();
    const record = try staged.encryptServerFlight(flight_len, out);
    staged.tx = next_tx;
    self.tx.deinit();
    self.* = staged;
    self.pending_write.mark();
    return record;
}

fn encryptServerFlight(
    self: *ServerHandshake,
    flight_len: u32,
    out: []u8,
) RecordLayer.EncryptError![]const u8 {
    const content_limit: u32 = @as(u32, self.tx.inner_limit) - 1;
    if (flight_len <= content_limit)
        return self.tx.encryptPrepared(.handshake, flight_len, out);

    const record_count = @divFloor(flight_len - 1, content_limit) + 1;
    const total_len = flight_len + record_count * RecordLayer.overhead;
    if (out.len < total_len) return error.BufferTooShort;

    // Move later fragments from the end toward their final record payloads.
    // This bounded pass touches each plaintext byte at most once and never
    // overwrites a fragment that still awaits encryption.
    var index = record_count;
    while (index > 1) {
        index -= 1;
        const source_offset = index * content_limit;
        const fragment_len = @min(content_limit, flight_len - source_offset);
        const target_offset = source_offset + index * RecordLayer.overhead + frame.header_len;
        @memmove(
            out[target_offset..][0..fragment_len],
            out[frame.header_len + source_offset ..][0..fragment_len],
        );
    }

    index = 0;
    while (index < record_count) : (index += 1) {
        const source_offset = index * content_limit;
        const fragment_len = @min(content_limit, flight_len - source_offset);
        const record_offset = source_offset + index * RecordLayer.overhead;
        const record = try self.tx.encryptPrepared(
            .handshake,
            fragment_len,
            out[record_offset..],
        );
        assert(record.len == fragment_len + RecordLayer.overhead);
    }
    return out[0..total_len];
}

pub fn sendServerFlightBuffered(
    self: *ServerHandshake,
    out: *FlightBuffer,
) FlightError!?[]u8 {
    const record = (try self.sendServerFlight(&out.buffer)) orelse return null;
    out.resize(@intCast(record.len));
    return out.slice();
}

const RetiredLayers = struct {
    rx: ?RecordLayer.Rx = null,
    tx: ?RecordLayer.Tx = null,
    early: ?RecordLayer.Rx = null,

    fn deinit(self: *RetiredLayers) void {
        if (self.rx) |*layer| layer.deinit();
        if (self.tx) |*layer| layer.deinit();
        if (self.early) |*layer| layer.deinit();
        self.* = undefined;
    }

    fn secureZeroMovedFrom(self: *RetiredLayers) void {
        if (self.rx) |*layer| layer.secureZeroMovedFrom();
        if (self.tx) |*layer| layer.secureZeroMovedFrom();
        if (self.early) |*layer| layer.secureZeroMovedFrom();
    }
};

/// Copy back what the peer's last message said, rather than how far the
/// handshake got. `handleRecord` runs every message against a staged copy and
/// discards that copy when it fails, so these fields are the caller's only
/// record of a refusal: which alert the peer sent, which required extension it
/// omitted, and which groups its ClientHello offered (#261). Each copy is
/// unconditional because a staged field that did not change copies back
/// unchanged; a new field of this kind belongs in this list, or the caller
/// loses it on exactly the path that needs it.
fn retainPeerReport(self: *ServerHandshake, staged: *const ServerHandshake) void {
    self.last_peer_alert = staged.last_peer_alert;
    self.core.missing_extension = staged.core.missing_extension;
    self.peer_offered_groups = staged.peer_offered_groups;
}

pub fn handleRecord(self: *ServerHandshake, record: []u8, out: []u8) HandleError!Event {
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.isConnected()) {
        const event = try handshake.serverHandleConnected(self, record, out);
        if (event == .key_update and event.key_update.response != null) self.pending_write.mark();
        return event;
    }

    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: RetiredLayers = .{};
    const event = staged.handleHandshakeRecord(record, out, &retired) catch |err| {
        retired.secureZeroMovedFrom();
        if (retired.rx != null) staged.rx.deinit();
        if (retired.tx != null) staged.tx.deinit();
        retainPeerReport(self, &staged);
        // `staged.ch_buf` shares the caller's storage, so its length may have
        // advanced beyond `self.ch_buf.len` before the record failed.
        const ch_used = @max(self.ch_buf.len, staged.ch_buf.len);
        if (ch_used != 0) {
            assert(ch_used <= self.ch_buf.buffer.len);
            crypto.secureZero(u8, self.ch_buf.buffer[0..ch_used]);
            self.ch_buf.clear();
            self.ch_expected = 0;
        }
        self.fin_fallback.secureClear();
        staged.fin_fallback.secureClear();
        return err;
    };
    retired.deinit();
    self.* = staged;
    if (event == .write) self.pending_write.mark();
    return event;
}

fn handleHandshakeRecord(
    self: *ServerHandshake,
    record: []u8,
    out: []u8,
    retired: *RetiredLayers,
) HandleError!Event {
    return switch (self.state()) {
        .wait_ch => self.handleWaitClientHello(record, out),
        .wait_client_finished => self.handleWaitClientFinished(record, retired),
        .connected, .extracted => unreachable,
    };
}

fn processAlert(self: *ServerHandshake, content: []const u8) HandleError!Event {
    const parsed = try alert.parse(content);
    if (parsed.isCloseNotify()) return .closed;
    self.last_peer_alert = parsed;
    return error.PeerAlert;
}

fn handleWaitClientHello(self: *ServerHandshake, record: []u8, out: []u8) HandleError!Event {
    const hdr = try frame.parseHeader(record);
    if (record.len < frame.header_len + hdr.length()) return error.IncompleteRecord;
    const content = record[frame.header_len..][0..hdr.length()];
    if (self.ch_buf.len != 0 and hdr.content_type != .handshake) {
        if (hdr.content_type == .alert) return self.processAlert(content);
        return error.UnexpectedRecord;
    }
    return switch (hdr.content_type) {
        .change_cipher_spec => blk: {
            if (self.core.state() != .wait_client_hello2) return error.UnexpectedRecord;
            try handshake.validateChangeCipherSpec(content);
            break :blk .none;
        },
        .alert => self.processAlert(content),
        .handshake => if (hdr.length() == 0)
            error.UnexpectedRecord
        else
            self.handleClientHelloRecord(record, out),
        .application_data => self.skipHelloRetryEarlyData(hdr.length()),
        else => error.UnexpectedRecord,
    };
}

fn skipHelloRetryEarlyData(self: *ServerHandshake, wire_len: u16) HandleError!Event {
    if (self.core.earlyDataSkipWindow() != .await_client_hello2) return error.UnexpectedRecord;
    if (wire_len <= aead.tag_len) return error.RecordTooShort;
    try self.core.skipEarlyData(wire_len);
    return .none;
}

fn handleClientHelloRecord(
    self: *ServerHandshake,
    record: []const u8,
    out: []u8,
) HandleError!Event {
    const hdr = try frame.parseHeader(record);
    const body = record[frame.header_len..][0..hdr.length()];
    if (self.ch_buf.len != 0) return self.continueClientHelloFragment(body, out);
    if (body.len < handshake_header_len) return self.startClientHelloHeader(body);
    if (body[0] != @backingInt(HandshakeType.client_hello)) return error.UnexpectedMessage;
    const body_len = (@as(u24, body[1]) << 16) | (@as(u24, body[2]) << 8) | body[3];
    const total = @as(usize, handshake_header_len) + @as(usize, body_len);
    if (total <= body.len) return .{ .write = try self.processClientHelloMessage(body, out) };
    if (self.ch_buf.buffer.len == 0 or total > self.ch_buf.buffer.len)
        return error.IncompleteRecord;
    self.ch_buf.appendSliceAssumeCapacity(body);
    self.ch_expected = @intCast(total);
    return .none;
}

fn startClientHelloHeader(self: *ServerHandshake, body: []const u8) HandleError!Event {
    if (self.ch_buf.buffer.len == 0) return error.IncompleteRecord;
    self.ch_buf.appendSlice(body) catch return error.IncompleteRecord;
    self.ch_expected = 0;
    return .none;
}

fn continueClientHelloFragment(
    self: *ServerHandshake,
    body: []const u8,
    out: []u8,
) HandleError!Event {
    const header_bytes = if (self.ch_expected == 0)
        @min(body.len, handshake_header_len - self.ch_buf.len)
    else
        0;
    if (self.ch_expected == 0) try self.finishClientHelloHeader(body);
    if (self.ch_expected == 0) return .none;
    const remaining = body[header_bytes..];
    const needed = self.ch_expected - self.ch_buf.len;
    const take = @min(remaining.len, needed);
    self.ch_buf.appendSlice(remaining[0..take]) catch return error.IncompleteRecord;
    if (remaining.len != take) return error.UnexpectedMessage;
    if (self.ch_buf.len < self.ch_expected) return .none;
    const msg = self.ch_buf.constSlice()[0..self.ch_expected];
    // Evaluate before clearing so a failed completing fragment keeps
    // `ch_buf.len == ch_expected`; `handleRecord`'s rollback wipe uses
    // `@max(self.ch_buf.len, staged.ch_buf.len)` to zero the whole message.
    const response = try self.processClientHelloMessage(msg, out);
    self.ch_buf.clear();
    self.ch_expected = 0;
    return .{ .write = response };
}

fn finishClientHelloHeader(self: *ServerHandshake, body: []const u8) HandleError!void {
    const needed = handshake_header_len - self.ch_buf.len;
    const take = @min(body.len, needed);
    self.ch_buf.appendSlice(body[0..take]) catch return error.IncompleteRecord;
    if (self.ch_buf.len < handshake_header_len) return;
    const bytes = self.ch_buf.constSlice();
    if (bytes[0] != @backingInt(HandshakeType.client_hello)) return error.UnexpectedMessage;
    const body_len = (@as(u24, bytes[1]) << 16) | (@as(u24, bytes[2]) << 8) | bytes[3];
    const total = @as(usize, handshake_header_len) + @as(usize, body_len);
    if (total > self.ch_buf.buffer.len) return error.IncompleteRecord;
    self.ch_expected = @intCast(total);
}

fn handleWaitClientFinished(
    self: *ServerHandshake,
    record: []u8,
    retired: *RetiredLayers,
) HandleError!Event {
    const hdr = try frame.parseHeader(record);
    if (record.len < frame.header_len + hdr.length()) return error.IncompleteRecord;
    if (self.clientFlightPending() and hdr.content_type != .application_data)
        return error.UnexpectedMessage;
    switch (hdr.content_type) {
        .change_cipher_spec => {
            try handshake.validateChangeCipherSpec(record[frame.header_len..][0..hdr.length()]);
            return .none;
        },
        .application_data => {},
        .alert, .handshake => return error.UnexpectedMessage,
        else => return error.UnexpectedRecord,
    }
    if (self.early_rx != null and !self.core.endOfEarlyDataReceived())
        return self.handleEarlyRecord(record, retired);
    if (self.core.earlyDataSkipWindow() == .trial_decrypt) {
        const decrypted = handshake.decryptProtected(&self.rx, record) catch |err| switch (err) {
            error.AuthenticationFailed => {
                try self.core.skipEarlyData(hdr.length());
                return .none;
            },
            else => return err,
        };
        self.core.closeEarlyDataSkipWindow();
        return self.handleClientFlightRecord(decrypted, retired);
    }
    const decrypted = try handshake.decryptProtected(&self.rx, record);
    return self.handleClientFlightRecord(decrypted, retired);
}

fn handleEarlyRecord(
    self: *ServerHandshake,
    record: []u8,
    retired: *RetiredLayers,
) HandleError!Event {
    const decrypted = try handshake.decryptProtected(&self.early_rx.?, record);
    switch (decrypted.content_type) {
        .application_data => {
            try self.core.receiveEarlyData(@intCast(decrypted.content.len));
            self.post_handshake_count = 0;
            return .{ .application_data = decrypted.content };
        },
        .handshake => {
            if (decrypted.content.len != 4) return error.UnexpectedMessage;
            if (decrypted.content[0] != @backingInt(HandshakeType.end_of_early_data))
                return error.UnexpectedMessage;
            if (decrypted.content[1] != 0 or decrypted.content[2] != 0 or
                decrypted.content[3] != 0) return error.UnexpectedMessage;
            var slots: [4]level.Output = undefined;
            self.core.queue = .init(&slots);
            try self.provideClientFlight(.early, decrypted.content);
            self.discardCoreOutputs();
            retired.early = self.early_rx;
            if (self.early_rx) |*early| early.secureZeroMovedFrom();
            self.early_rx = null;
            return .none;
        },
        else => return error.UnexpectedMessage,
    }
}

fn handleClientFlightRecord(
    self: *ServerHandshake,
    decrypted: RecordLayer.DecryptedRecord,
    retired: *RetiredLayers,
) HandleError!Event {
    if (self.clientFlightPending() and decrypted.content_type != .handshake)
        return error.UnexpectedMessage;
    return switch (decrypted.content_type) {
        .handshake => blk: {
            if (decrypted.content.len == 0) return error.UnexpectedMessage;
            try self.processClientFlightFragment(decrypted.content, retired);
            break :blk .none;
        },
        .alert => self.processAlert(decrypted.content),
        else => error.UnexpectedRecord,
    };
}

fn processClientFlightFragment(
    self: *ServerHandshake,
    content: []const u8,
    retired: *RetiredLayers,
) ClientFinishedError!void {
    var slots: [8]level.Output = undefined;
    self.core.queue = .init(&slots);
    const pending = self.clientFlightPending();
    if (pending) try self.appendClientFlightFragment(content);
    // Mirror `handleClientHelloRecord`'s zero-copy fast path: with no pending
    // fragment, parse `content` in place and retain only an unfinished suffix
    // in reassembly storage.
    const fragment = if (pending) self.clientFlightFragment() else content;
    var consumed: u32 = 0;
    var reader: HandshakeReader = .init(fragment);
    while (true) {
        const next = reader.next() catch |err| switch (err) {
            error.UnexpectedEof => break,
        };
        const msg = next orelse break;
        if (self.isConnected()) return error.UnexpectedMessage;
        try self.provideClientFlight(.handshake, msg.raw);
        consumed = @intCast(reader.r.end);
        if (self.isConnected()) {
            if (reader.r.remaining().len != 0) return error.UnexpectedMessage;
            try self.installApplicationReadLayer(retired);
        }
    }
    self.discardCoreOutputs();
    if (pending) {
        if (consumed == 0) return;
        self.consumeClientFlightPrefix(consumed);
        return;
    }
    if (consumed < content.len) try self.appendClientFlightFragment(content[consumed..]);
}

/// ClientHello reassembly storage doubles as the client-flight buffer in
/// `wait_client_finished`; the two phases never overlap. Only when the
/// caller supplied none does the small inline fallback take over.
fn clientFlightUsesReassembly(self: *const ServerHandshake) bool {
    return self.ch_buf.buffer.len != 0;
}

fn clientFlightLen(self: *const ServerHandshake) usize {
    return if (self.clientFlightUsesReassembly())
        self.ch_buf.len
    else
        @intCast(self.fin_fallback.len);
}

fn clientFlightPending(self: *const ServerHandshake) bool {
    return self.clientFlightLen() != 0;
}

fn appendClientFlightFragment(
    self: *ServerHandshake,
    content: []const u8,
) error{UnexpectedMessage}!void {
    if (self.clientFlightUsesReassembly()) {
        self.ch_buf.appendSlice(content) catch return error.UnexpectedMessage;
        return;
    }
    self.fin_fallback.appendSlice(content) catch return error.UnexpectedMessage;
}

fn clientFlightFragment(self: *const ServerHandshake) []const u8 {
    return if (self.clientFlightUsesReassembly())
        self.ch_buf.constSlice()
    else
        self.fin_fallback.constSlice();
}

fn consumeClientFlightPrefix(self: *ServerHandshake, consumed: usize) void {
    if (self.clientFlightUsesReassembly()) {
        const fragment = self.ch_buf.slice();
        const remaining = fragment[consumed..];
        @memmove(self.ch_buf.buffer[0..remaining.len], remaining);
        crypto.secureZero(u8, self.ch_buf.buffer[remaining.len..fragment.len]);
        self.ch_buf.len = remaining.len;
        return;
    }
    const fragment = self.fin_fallback.slice();
    const remaining = fragment[consumed..];
    @memmove(self.fin_fallback.buffer[0..remaining.len], remaining);
    crypto.secureZero(u8, self.fin_fallback.buffer[remaining.len..fragment.len]);
    self.fin_fallback.len = @intCast(remaining.len);
}

fn provideClientFlight(
    self: *ServerHandshake,
    provided: level.Level,
    msg: []const u8,
) CoreError!void {
    self.core.provideClientFlight(provided, msg) catch |err| return switch (err) {
        error.WrongLevel => error.UnexpectedMessage,
        else => err,
    };
}

fn installApplicationReadLayer(self: *ServerHandshake, retired: *RetiredLayers) !void {
    var secrets = self.core.applicationSecrets().?;
    defer secrets.secureZero();
    const next_rx = try makeRxRecordLayerLimited(
        self.core.selectedSuite().?,
        secrets.client[0..secrets.len],
        self.rx.inner_limit,
    );
    retired.rx = self.rx;
    self.rx = next_rx;
}

pub fn processClientFinished(self: *ServerHandshake, record: []u8) ClientFinishedError!void {
    assert(self.state() == .wait_client_finished);
    assert(!self.clientFlightPending());
    if (self.early_rx != null and !self.core.endOfEarlyDataReceived())
        return error.UnexpectedMessage;
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: RetiredLayers = .{};
    errdefer if (retired.rx != null) staged.rx.deinit();
    const decrypted = try handshake.decryptProtected(&staged.rx, record);
    if (decrypted.content_type != .handshake) return error.UnexpectedRecord;
    try staged.processClientFinishedMessageTransactional(decrypted.content, &retired);
    if (retired.rx) |*old| old.deinit();
    self.* = staged;
}

pub fn processClientFinishedMessage(
    self: *ServerHandshake,
    plaintext: []const u8,
) ClientFinishedError!void {
    assert(self.state() == .wait_client_finished);
    assert(!self.clientFlightPending());
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: RetiredLayers = .{};
    errdefer if (retired.rx != null) staged.rx.deinit();
    try staged.processClientFinishedMessageTransactional(plaintext, &retired);
    if (retired.rx) |*old| old.deinit();
    self.* = staged;
}

fn processClientFinishedMessageTransactional(
    self: *ServerHandshake,
    plaintext: []const u8,
    retired: *RetiredLayers,
) ClientFinishedError!void {
    if (self.early_rx != null and !self.core.endOfEarlyDataReceived())
        return error.UnexpectedMessage;
    var slots: [8]level.Output = undefined;
    self.core.queue = .init(&slots);
    var reader: HandshakeReader = .init(plaintext);
    while (try reader.next()) |msg| {
        if (self.isConnected()) return error.UnexpectedMessage;
        try self.provideClientFlight(.handshake, msg.raw);
    }
    if (!self.isConnected()) return error.UnexpectedMessage;
    try self.installApplicationReadLayer(retired);
    self.discardCoreOutputs();
}

pub fn receiveRecord(self: *ServerHandshake, record: []u8) ReceiveError!ReceiveEvent {
    assert(self.isConnected());
    return handshake.serverReceiveRecord(self, record);
}

pub fn receiveKtlsRecord(
    self: *ServerHandshake,
    content_type: frame.ContentType,
    content: []u8,
) ReceiveError!ReceiveEvent {
    assert(self.isConnected());
    return handshake.serverReceivePlaintext(self, content_type, content);
}

pub fn sendKeyUpdate(
    self: *ServerHandshake,
    out: []u8,
    request: KeyUpdateRequest,
) SendError![]u8 {
    assert(self.isConnected());
    return handshake.sendKeyUpdate(.server, self, out, request);
}

pub fn ratchetKtlsTx(self: *ServerHandshake, request: KeyUpdateRequest) SendError!void {
    assert(self.isConnected());
    return handshake.ratchetKtlsTx(.server, self, request);
}

pub fn sendAlert(
    self: *ServerHandshake,
    description: alert.Description,
    out: []u8,
) AlertError![]const u8 {
    if (self.pending_write.isPending()) return error.PendingWrite;
    const record: []const u8 = switch (self.state()) {
        .wait_ch => blk: {
            var msg: [2]u8 = undefined;
            const alert_level: alert.Level = if (description == .close_notify) .warning else .fatal;
            _ = alert.encode(&msg, alert_level, description) catch unreachable;
            break :blk try alert.plaintextRecord(&msg, out);
        },
        .wait_client_finished, .connected => try handshake.sendEstablishedAlert(
            self,
            description,
            out,
        ),
        .extracted => unreachable,
    };
    self.pending_write.mark();
    return record;
}

/// RFC 8449 §4 — largest application fragment the current TX epoch accepts.
pub fn maxOutboundPlaintext(self: *const ServerHandshake) usize {
    assert(self.isConnected());
    return @min(frame.max_plaintext_len, @as(usize, self.tx.inner_limit) - 1);
}

/// RFC 8446 §5.5 — true when the next application-data record would reach the
/// suite's AEAD usage limit. Send KeyUpdate(update_not_requested) first; the
/// limit blocks application data only, so KeyUpdate and alerts stay sendable.
pub fn txKeyUpdateDue(self: *const ServerHandshake) bool {
    assert(self.isConnected());
    return self.tx.keyUpdateDue();
}

/// RFC 8449 §4 — largest application fragment the current RX epoch accepts.
pub fn maxInboundPlaintext(self: *const ServerHandshake) usize {
    assert(self.isConnected());
    return @min(frame.max_plaintext_len, @as(usize, self.rx.inner_limit) - 1);
}

pub fn sendApplicationData(
    self: *ServerHandshake,
    plaintext: []const u8,
    out: []u8,
) SendError![]u8 {
    assert(self.isConnected());
    return handshake.sendApplicationData(self, plaintext, out);
}

pub fn sendPreparedApplicationData(
    self: *ServerHandshake,
    plaintext_len: usize,
    out: []u8,
) SendError![]u8 {
    assert(self.isConnected());
    return handshake.sendPreparedApplicationData(self, plaintext_len, out);
}

pub fn txKtlsInfo(self: *const ServerHandshake) RecordLayer.KtlsInfo {
    assert(self.isConnected());
    var key = self.core.suite.serverAppKey();
    defer key.secureZero();
    return RecordLayer.ktlsInfoFromKey(&key, self.tx.iv, self.tx.seq);
}

pub fn markKtlsTxInstalled(self: *ServerHandshake) KtlsTxTransferError!void {
    assert(self.isConnected());
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.key_update_obligation == .response_owed) return error.PendingKeyUpdateResponse;
    if (self.ticket_nonce_state == .prepared) return error.PendingTicket;
    self.tx_owner = .kernel;
}

pub fn rxKtlsInfo(self: *const ServerHandshake) RecordLayer.KtlsInfo {
    assert(self.isConnected());
    var key = self.core.suite.clientAppKey();
    defer key.secureZero();
    return RecordLayer.ktlsInfoFromKey(&key, self.rx.iv, self.rx.seq);
}

pub fn receiveApplicationData(self: *ServerHandshake, record: []u8) ReceiveError![]const u8 {
    assert(self.isConnected());
    if (self.ku_frag.len != 0) return error.UnexpectedRecord;
    const decrypted = try handshake.decryptProtected(&self.rx, record);
    if (decrypted.content_type != .application_data) return error.UnexpectedRecord;
    return decrypted.content;
}
