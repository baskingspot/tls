//! The compact established-session engine for the client role: what a
//! connected TLS 1.3 client connection needs for the rest of its life, and
//! nothing else.
//!
//! Constructed only by `ClientHandshake.extractEstablished` at handshake
//! completion; there is no other way to make one. 224 bytes against
//! ClientHandshake's 4,720 (21x smaller, Zig 0.17.1 aarch64-linux, OpenSSL
//! lane), so a client slot keeps the handshake engine in worker scratch and
//! one of these per live connection. The record layers embed backend AEAD
//! contexts, so the absolute size is lane-dependent (larger with the inline
//! handles of AWS-LC, BoringSSL, and native); see the compactness test.
//!
//! The connected record paths are the same code the handshake engine runs
//! (shared in handshake.zig): record classification, KeyUpdate ratchet
//! discipline, the KeyUpdate response obligation, the TX latch, the
//! NewSessionTicket flood cap, and the consecutive-KeyUpdate flood cap.
//! RFC 8446 §4.6.1, §4.6.3, §5.1, §6.1, §6.2.
//!
//! The retained `suite` holds both application traffic secrets and the
//! resumption master secret, so post-handshake NewSessionTickets can still be
//! derived with `deriveSessionTicket`. kTLS callers keep using
//! `ClientHandshake`.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const mem = std.mem;

const stdx = @import("stdx");
const buffer = stdx.buffer;

const alert = @import("alert.zig");
const frame = @import("frame.zig");
const handshake = @import("handshake.zig");
const NewSessionTicket = handshake.NewSessionTicket;
const hkdf = @import("hkdf.zig");
const NamedGroup = @import("kex.zig").NamedGroup;
const PendingWrite = @import("pending_write.zig").PendingWrite;
const RecordLayer = @import("RecordLayer.zig");
const root = @import("root.zig");
const CipherSuite = root.CipherSuite;
const ClientAppSecrets = @import("suite_state.zig").ClientAppSecrets;

// Private on purpose: a pub self-alias is a self-referential declaration, and
// test.zig's refAllDeclsRecursive follows it as an unbounded runtime
// recursion (root.EstablishedClientSession.EstablishedClientSession...).
// Callers reach this type through the root export of this file, like
// ServerHandshake and ClientHandshake.
const EstablishedClientSession = @This();

/// Connected-state event shapes shared with the handshake engines.
pub const Event = handshake.Event;
pub const ReceiveEvent = handshake.ReceiveEvent;
pub const KeyUpdateRequest = handshake.KeyUpdateRequest;

pub const ReceiveError = handshake.ClientReceiveError;
pub const SendError = handshake.SendError;
pub const AlertError = handshake.AlertError;
pub const HandleError = ReceiveError || SendError;
pub const TicketError = error{ NoResumptionSecret, TicketIdentityTooLong };

/// Caller-owned resumption ticket material derived from a NewSessionTicket.
/// The caller stores these and offers them later in a pre_shared_key
/// extension to resume a session. RFC 8446 §4.6.1, §4.2.11.
pub const SessionTicket = struct {
    /// Maximum ticket identity accepted from a server. Foreign servers
    /// (such as OpenSSL) can emit tickets larger than this library's own
    /// 256-byte server issuance cap.
    pub const max_identity_len = 512;

    /// Opaque ticket identity bytes (copied from the NewSessionTicket). The
    /// caller owns this storage; tls copies into the fixed-capacity buffer.
    identity: buffer.Array(u8, max_identity_len),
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
    /// SNI host name authenticated on the issuing connection (RFC 8446 §4.6.1).
    /// Empty when the issuing connection sent no SNI.
    server_name: buffer.Array(u8, 255),

    /// A ticket with empty identity, PSK, ALPN, and server_name storage and
    /// the given resumption metadata.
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
            .server_name = .empty,
        };
    }

    /// Assemble a storable ticket from a parsed NewSessionTicket, its derived
    /// PSK, and the connection metadata the ticket binds. Shared by
    /// `ClientHandshake.deriveSessionTicket` and
    /// `EstablishedClientSession.deriveSessionTicket` so both sides of
    /// extraction derive identical bytes.
    pub fn derive(
        cipher_suite: CipherSuite,
        nst: NewSessionTicket,
        psk: []const u8,
        server_name: ?[]const u8,
        alpn: ?[]const u8,
    ) error{TicketIdentityTooLong}!SessionTicket {
        if (nst.ticket.len > max_identity_len) return error.TicketIdentityTooLong;
        assert(psk.len <= 48);
        var ticket: SessionTicket = .init(
            nst.ticket_age_add,
            nst.ticket_lifetime,
            cipher_suite,
            nst.max_early_data_size,
        );
        ticket.identity.appendSliceAssumeCapacity(nst.ticket);
        if (alpn) |protocol| ticket.alpn_protocol.appendSliceAssumeCapacity(protocol);
        if (server_name) |name| ticket.server_name.appendSliceAssumeCapacity(name);
        ticket.psk.appendSliceAssumeCapacity(psk);
        return ticket;
    }

    /// True once `age_ms` reaches the ticket's RFC 8446 §4.6.1 lifetime
    /// (clamped to seven days). A zero-lifetime ticket is immediately expired.
    pub fn isExpired(self: *const SessionTicket, age_ms: u32) bool {
        if (self.ticket_lifetime == 0) return true;
        const max_sec: u64 = @min(self.ticket_lifetime, NewSessionTicket.max_ticket_lifetime_sec);
        return @as(u64, age_ms) >= max_sec * 1000;
    }

    /// RFC 8446 §4.6.1 — a ticket must only be offered to the server identity
    /// that issued it. DNS names compare ASCII case-insensitively.
    pub fn matchesServerName(self: *const SessionTicket, server_name: ?[]const u8) bool {
        const stored = self.server_name.constSlice();
        const candidate = server_name orelse "";
        return std.ascii.eqlIgnoreCase(stored, candidate);
    }

    /// Erase the ticket identity, PSK capacity, and metadata.
    /// The ticket is invalid after this call.
    pub fn secureZero(self: *SessionTicket) void {
        crypto.secureZero(u8, mem.asBytes(self));
    }
};

/// Receive record layer: decrypt context, sequence number, base IV.
rx: RecordLayer.Rx,
/// Send record layer: encrypt context, sequence number, base IV.
tx: RecordLayer.Tx,
/// Application-traffic secrets plus the resumption master secret: the
/// KeyUpdate ratchet derives fresh record layers from the two traffic
/// secrets (RFC 8446 §4.6.3, §7.2), and `deriveSessionTicket` derives a PSK
/// from the resumption master secret (§4.6.1, §7.5).
suite: ClientAppSecrets,
/// The group the handshake selected. Survives extraction so a caller can
/// report whether the connection was post-quantum.
group: NamedGroup,
/// Consecutive post-handshake KeyUpdates without intervening application
/// data — the flood cap. A malicious peer cannot ratchet us forever.
key_update_count: u8,
/// Post-handshake NewSessionTickets without intervening application data —
/// a separate burst cap (RFC 8446 §4.6.1).
new_session_ticket_count: u8,
/// How the authenticated session was established: a resumption-PSK handshake
/// reports `resumed`, an external-PSK or certificate handshake does not.
psk_kind: ?hkdf.PskKind,
/// Most recent non-close_notify peer alert (RFC 8446 §6.2); close_notify
/// (§6.1) never sets it.
last_peer_alert: ?alert.Alert,
/// An inbound update_requested KeyUpdate must be answered before any
/// application data is sent (RFC 8446 §4.6.3).
key_update_obligation: handshake.KeyUpdateObligation,
/// TX latch: set when a call hands the caller bytes that must be written
/// before more engine output is safe. Mirrors ClientHandshake's.
pending_write: PendingWrite,

/// A connected client session over the given record layers and
/// application-secret suite, with no KeyUpdate in flight and nothing pending.
/// `ClientHandshake` calls this only from `extractEstablished`; construct one
/// that way, not directly.
pub fn init(
    rx: RecordLayer.Rx,
    tx: RecordLayer.Tx,
    suite: ClientAppSecrets,
    group: NamedGroup,
    psk_kind: ?hkdf.PskKind,
    key_update_count: u8,
    new_session_ticket_count: u8,
) EstablishedClientSession {
    return .{
        .rx = rx,
        .tx = tx,
        .suite = suite,
        .group = group,
        .key_update_count = key_update_count,
        .new_session_ticket_count = new_session_ticket_count,
        .psk_kind = psk_kind,
        .last_peer_alert = null,
        .key_update_obligation = .none,
        .pending_write = .idle,
    };
}

/// Release the backend AEAD contexts and zero every secret this engine owns.
pub fn deinit(self: *EstablishedClientSession) void {
    self.rx.deinit();
    self.tx.deinit();
    self.suite.secureZero();
    self.* = undefined;
}

/// The key-exchange group this session settled on. Always present: this
/// engine never offers `psk_ke`, so every handshake carries a key exchange.
pub fn negotiatedGroup(self: *const EstablishedClientSession) NamedGroup {
    return self.group;
}

/// The negotiated cipher suite, from the suite tag the session retained.
pub fn cipherSuite(self: *const EstablishedClientSession) CipherSuite {
    return self.suite.suite();
}

/// True when the authenticated handshake resumed via a session ticket PSK
/// (false for full certificate handshakes and external PSK handshakes).
pub fn isResumed(self: *const EstablishedClientSession) bool {
    return self.psk_kind == .resumption;
}

pub fn hasPendingWrite(self: *const EstablishedClientSession) bool {
    return self.pending_write.isPending();
}

pub fn completeWrite(self: *EstablishedClientSession) void {
    self.pending_write.clear();
}

/// RFC 8446 §4.6.3 — true after receiving update_requested until the required
/// update_not_requested response has been generated.
pub fn hasPendingKeyUpdateResponse(self: *const EstablishedClientSession) bool {
    return self.key_update_obligation == .response_owed;
}

/// Most recent non-close_notify peer alert, or null.
pub fn lastPeerAlert(self: *const EstablishedClientSession) ?alert.Alert {
    return self.last_peer_alert;
}

/// Process one complete encrypted record: decrypt, classify, and — for an
/// inbound update_requested KeyUpdate — produce the response record in `out`
/// encrypted under the old TX key (RFC 8446 §4.6.3). The same connected
/// handleRecord path the handshake engine runs.
pub fn handle(
    self: *EstablishedClientSession,
    record: []u8,
    out: []u8,
) HandleError!Event {
    if (self.pending_write.isPending()) return error.PendingWrite;
    return handshake.clientHandleConnected(self, record, out);
}

/// Decrypt and classify one complete record. RX-only: safe while an unrelated
/// TX record is in flight. A received update_requested KeyUpdate sets the
/// response obligation (`hasPendingKeyUpdateResponse`) without producing the
/// response — the caller serializes it against its own TX.
pub fn receive(self: *EstablishedClientSession, record: []u8) ReceiveError!ReceiveEvent {
    return handshake.clientReceiveRecord(self, record);
}

/// RFC 8449 §4 — largest application fragment the current TX epoch accepts.
pub fn maxOutboundPlaintext(self: *const EstablishedClientSession) usize {
    return @min(frame.max_plaintext_len, @as(usize, self.tx.inner_limit) - 1);
}

/// RFC 8449 §4 — largest application fragment the current RX epoch accepts.
pub fn maxInboundPlaintext(self: *const EstablishedClientSession) usize {
    return @min(frame.max_plaintext_len, @as(usize, self.rx.inner_limit) - 1);
}

/// Serialize and encrypt one application-data record under the current TX
/// key. Refuses while a KeyUpdate response is owed (RFC 8446 §4.6.3).
pub fn sendApplicationData(
    self: *EstablishedClientSession,
    plaintext: []const u8,
    out: []u8,
) SendError![]u8 {
    return handshake.sendApplicationData(self, plaintext, out);
}

/// Serialize and encrypt prepared plaintext already staged in `out` under the
/// current TX key.
pub fn sendPreparedApplicationData(
    self: *EstablishedClientSession,
    plaintext_len: usize,
    out: []u8,
) SendError![]u8 {
    return handshake.sendPreparedApplicationData(self, plaintext_len, out);
}

/// Send an alert through the established record path (encrypted).
/// close_notify is a warning-level alert; everything else is fatal
/// (RFC 8446 §6.1, §6.2).
pub fn sendAlert(
    self: *EstablishedClientSession,
    description: alert.Description,
    out: []u8,
) AlertError![]const u8 {
    return handshake.sendEstablishedAlert(self, description, out);
}

/// Serialize, encrypt, and send a KeyUpdate; then ratchet the TX key so the
/// update takes effect for subsequent records (RFC 8446 §4.6.3).
pub fn sendKeyUpdate(
    self: *EstablishedClientSession,
    out: []u8,
    request: KeyUpdateRequest,
) SendError![]const u8 {
    return handshake.clientSendKeyUpdate(self, out, request);
}

/// Derive and install the next TX traffic key after an external record layer
/// has sent a KeyUpdate under the old key. `request` must match that record;
/// update_not_requested also satisfies any owed response.
pub fn ratchetTx(self: *EstablishedClientSession, request: KeyUpdateRequest) SendError!void {
    return handshake.ratchetKtlsTx(.client, self, request);
}

/// Derive a storable resumption ticket from a post-handshake NewSessionTicket
/// (RFC 8446 §4.6.1). `server_name` is the SNI name authenticated on this
/// connection (null for none or an address literal); `alpn` is the selected
/// protocol (null when none). Both are written into the ticket so a later
/// handshake can bind the offer to the same server identity and ALPN.
pub fn deriveSessionTicket(
    self: *const EstablishedClientSession,
    nst: NewSessionTicket,
    server_name: ?[]const u8,
    alpn: ?[]const u8,
) TicketError!SessionTicket {
    if (nst.ticket.len > SessionTicket.max_identity_len) return error.TicketIdentityTooLong;
    var psk: [48]u8 = undefined;
    defer crypto.secureZero(u8, &psk);
    const suite = self.suite.suite();
    try self.suite.resumptionPsk(nst.ticket_nonce, &psk);
    const len: u8 = if (suite == .aes_256_gcm_sha384) 48 else 32;
    return SessionTicket.derive(suite, nst, psk[0..len], server_name, alpn);
}
