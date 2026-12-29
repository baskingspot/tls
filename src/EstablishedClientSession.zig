//! The compact established-session engine for the client role: what a
//! connected TLS 1.3 client connection needs for the rest of its life, and
//! nothing else.
//!
//! Constructed only by `ClientHandshake.extractEstablished` at handshake
//! completion; there is no other way to make one. 304 bytes against
//! ClientHandshake's 1,840 (about 6x smaller, Zig 0.17.1 aarch64-linux,
//! OpenSSL lane), so a client slot keeps the handshake engine in worker scratch and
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
//! The retained `suite` holds both application traffic secrets, the
//! resumption master secret, and the exporter secret, so post-handshake
//! NewSessionTickets and exporters remain available. kTLS callers keep using
//! `ClientHandshake`.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const mem = std.mem;

const stdx = @import("stdx");
const buffer = stdx.buffer;

const alert = @import("alert.zig");
const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const frame = @import("frame.zig");
const handshake = @import("handshake.zig");
const NewSessionTicket = handshake.NewSessionTicket;
const hkdf = @import("hkdf.zig");
const NamedGroup = @import("kex.zig").NamedGroup;
const PendingWrite = @import("pending_write.zig").PendingWrite;
const RecordLayer = @import("RecordLayer.zig");
const ClientAppSecrets = @import("suite_state.zig").ClientAppSecrets;
const wire = @import("wire.zig");

pub const AlertError = handshake.AlertError;
pub const ReceiveError = handshake.ClientReceiveError;
/// Connected-state event shapes shared with the handshake engines.
pub const Event = handshake.Event;
pub const KeyUpdateRequest = handshake.KeyUpdateRequest;
pub const ReceiveEvent = handshake.ReceiveEvent;
pub const SendError = handshake.SendError;

// Private on purpose: a pub self-alias is a self-referential declaration, and
// test.zig's refAllDeclsRecursive follows it as an unbounded runtime
// recursion (root.EstablishedClientSession.EstablishedClientSession...).
// Callers reach this type through the root export of this file, like
// ServerHandshake and ClientHandshake.
const EstablishedClientSession = @This();
pub const HandleError = ReceiveError || SendError;
pub const TicketError = error{ NoResumptionSecret, TicketIdentityTooLong };

/// Caller-owned resumption ticket material derived from a NewSessionTicket.
/// The caller stores these and offers them later in a pre_shared_key
/// extension to resume a session. RFC 8446 §4.6.1, §4.2.11.
///
/// The fixed-capacity struct is 1,096 bytes. A client session cache can keep
/// `encode` bytes (~160 bytes for a typical ticket) and resume directly from
/// `decodeView` without inflating a `SessionTicket`.
pub const SessionTicket = struct {
    /// Maximum ticket identity accepted from a server. Foreign servers
    /// (such as OpenSSL) can emit tickets larger than this library's own
    /// 256-byte server issuance cap.
    pub const max_identity_len = 512;
    /// Maximum PSK capacity: SHA-384 output length. RFC 8446 §7.1.
    pub const max_psk_len = 48;
    /// Maximum ALPN protocol name length (RFC 7301 §3.1).
    pub const max_alpn_len = 255;
    /// Maximum SNI host name length this struct stores.
    pub const max_server_name_len = 255;
    /// Compact encoding version tag.
    pub const format_version: u8 = 1;

    /// Largest possible compact encoding: every field at capacity.
    pub const max_encoded_len: usize = 1 + 2 + 4 + 4 + 1 + 4 +
        2 + max_identity_len +
        2 + max_psk_len +
        2 + max_alpn_len +
        2 + max_server_name_len;

    /// Errors from `decode` and `decodeView`.
    pub const DecodeError = error{
        UnexpectedEof,
        TrailingBytes,
        UnsupportedVersion,
        InvalidCipherSuite,
        InvalidEarlyDataFlag,
        EmptyIdentity,
        IdentityTooLong,
        InvalidPskLength,
        AlpnTooLong,
        ServerNameTooLong,
    };

    /// Zero-copy borrowed view of a compact-encoded ticket decoded with
    /// `decodeView`, or of an in-memory ticket through `view`. All slices
    /// borrow the source buffer and are valid only for its lifetime.
    pub const View = struct {
        identity: []const u8,
        psk: []const u8,
        ticket_age_add: u32,
        ticket_lifetime: u32,
        max_early_data_size: ?u32,
        cipher_suite: CipherSuite,
        alpn_protocol: []const u8,
        server_name: []const u8,

        /// Compact encoded size of this view's active bytes.
        pub fn encodedLen(self: *const View) usize {
            const early_data_len: usize = if (self.max_early_data_size != null) 1 + 4 else 1;
            return 1 + 2 + 4 + 4 + early_data_len +
                2 + self.identity.len +
                2 + self.psk.len +
                2 + self.alpn_protocol.len +
                2 + self.server_name.len;
        }

        /// Pack the active bytes into `out`. Requires a non-empty identity and
        /// a PSK matching the suite's hash; `decode` rejects otherwise.
        pub fn encode(self: *const View, out: []u8) error{BufferTooShort}![]u8 {
            assertEncodable(self);
            const len = self.encodedLen();
            if (out.len < len) return error.BufferTooShort;
            var w: wire.Writer = .init(out);
            w.appendAssumeCapacity(u8, format_version);
            w.appendAssumeCapacity(CipherSuite, self.cipher_suite);
            w.appendAssumeCapacity(u32, self.ticket_age_add);
            w.appendAssumeCapacity(u32, self.ticket_lifetime);
            if (self.max_early_data_size) |max_early| {
                w.appendAssumeCapacity(u8, 1);
                w.appendAssumeCapacity(u32, max_early);
            } else {
                w.appendAssumeCapacity(u8, 0);
            }
            w.appendAssumeCapacity(u16, @intCast(self.identity.len));
            w.appendSliceAssumeCapacity(self.identity);
            w.appendAssumeCapacity(u16, @intCast(self.psk.len));
            w.appendSliceAssumeCapacity(self.psk);
            w.appendAssumeCapacity(u16, @intCast(self.alpn_protocol.len));
            w.appendSliceAssumeCapacity(self.alpn_protocol);
            w.appendAssumeCapacity(u16, @intCast(self.server_name.len));
            w.appendSliceAssumeCapacity(self.server_name);
            assert(w.end == len);
            return w.buffered();
        }

        /// True once `age_ms` reaches the ticket's RFC 8446 §4.6.1 lifetime
        /// (clamped to seven days). A zero-lifetime ticket is immediately expired.
        pub fn isExpired(self: *const View, age_ms: u32) bool {
            return isLifetimeExpired(self.ticket_lifetime, age_ms);
        }

        /// RFC 8446 §4.6.1 — a ticket must only be offered to the server
        /// identity that issued it. DNS names compare ASCII case-insensitively.
        pub fn matchesServerName(self: *const View, server_name: ?[]const u8) bool {
            return serverNameMatches(self.server_name, server_name);
        }

        /// Copy this view into the fixed-capacity struct. Rejects slices that
        /// do not fit or do not satisfy the ticket contract.
        pub fn toTicket(self: *const View) DecodeError!SessionTicket {
            try validateView(self);
            var ticket: SessionTicket = .init(
                self.ticket_age_add,
                self.ticket_lifetime,
                self.cipher_suite,
                self.max_early_data_size,
            );
            ticket.identity.appendSliceAssumeCapacity(self.identity);
            ticket.psk.appendSliceAssumeCapacity(self.psk);
            ticket.alpn_protocol.appendSliceAssumeCapacity(self.alpn_protocol);
            ticket.server_name.appendSliceAssumeCapacity(self.server_name);
            return ticket;
        }
    };

    /// Opaque ticket identity bytes (copied from the NewSessionTicket). The
    /// caller owns this storage; tls copies into the fixed-capacity buffer.
    identity: buffer.Array(u8, max_identity_len),
    /// PSK derived from the resumption_master_secret and the ticket nonce
    /// (HKDF-Expand-Label(resumption_master_secret, "resumption", nonce,
    /// Hash.length)). RFC 8446 §4.6.1, §7.4/§7.5. Capacity covers SHA-384.
    psk: buffer.Array(u8, max_psk_len),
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
    alpn_protocol: buffer.Array(u8, max_alpn_len),
    /// Reference identity authenticated on the issuing connection
    /// (RFC 8446 §4.6.1): the full configured host name, including an
    /// address literal that sent no SNI. Empty when the issuing connection
    /// had no reference identity.
    server_name: buffer.Array(u8, max_server_name_len),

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
        assert(psk.len == pskLenFor(cipher_suite));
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

    /// Borrow this ticket's fields as a `View`.
    pub fn view(self: *const SessionTicket) View {
        return .{
            .identity = self.identity.constSlice(),
            .psk = self.psk.constSlice(),
            .ticket_age_add = self.ticket_age_add,
            .ticket_lifetime = self.ticket_lifetime,
            .max_early_data_size = self.max_early_data_size,
            .cipher_suite = self.cipher_suite,
            .alpn_protocol = self.alpn_protocol.constSlice(),
            .server_name = self.server_name.constSlice(),
        };
    }

    /// Compact encoded size of the active bytes. A typical ticket is ~160
    /// bytes instead of the 1,096-byte struct.
    pub fn encodedLen(self: *const SessionTicket) usize {
        const borrowed = self.view();
        return borrowed.encodedLen();
    }

    /// Encode the active bytes into `out` as a compact versioned ticket.
    pub fn encode(self: *const SessionTicket, out: []u8) error{BufferTooShort}![]u8 {
        const borrowed = self.view();
        return borrowed.encode(out);
    }

    /// Decode a compact ticket into a borrowed `View` over `bytes`. The view
    /// is only valid for the lifetime of `bytes`.
    pub fn decodeView(bytes: []const u8) DecodeError!View {
        var r: wire.Reader = .init(bytes);
        const version = r.read(u8) catch return error.UnexpectedEof;
        if (version != format_version) return error.UnsupportedVersion;
        const suite_raw = r.read(u16) catch return error.UnexpectedEof;
        const cipher_suite = CipherSuite.fromWire(suite_raw) orelse
            return error.InvalidCipherSuite;
        const ticket_age_add = r.read(u32) catch return error.UnexpectedEof;
        const ticket_lifetime = r.read(u32) catch return error.UnexpectedEof;
        const early_flag = r.read(u8) catch return error.UnexpectedEof;
        const max_early_data_size: ?u32 = switch (early_flag) {
            0 => null,
            1 => r.read(u32) catch return error.UnexpectedEof,
            else => return error.InvalidEarlyDataFlag,
        };
        const identity_len = r.read(u16) catch return error.UnexpectedEof;
        if (identity_len == 0) return error.EmptyIdentity;
        if (identity_len > max_identity_len) return error.IdentityTooLong;
        const identity = r.readSlice(@as(usize, identity_len)) catch
            return error.UnexpectedEof;
        const psk_len = r.read(u16) catch return error.UnexpectedEof;
        if (psk_len != pskLenFor(cipher_suite)) return error.InvalidPskLength;
        const psk = r.readSlice(@as(usize, psk_len)) catch return error.UnexpectedEof;
        const alpn_len = r.read(u16) catch return error.UnexpectedEof;
        if (alpn_len > max_alpn_len) return error.AlpnTooLong;
        const alpn_protocol = r.readSlice(@as(usize, alpn_len)) catch
            return error.UnexpectedEof;
        const server_name_len = r.read(u16) catch return error.UnexpectedEof;
        if (server_name_len > max_server_name_len) return error.ServerNameTooLong;
        const server_name = r.readSlice(@as(usize, server_name_len)) catch
            return error.UnexpectedEof;
        if (r.end != bytes.len) return error.TrailingBytes;
        return .{
            .identity = identity,
            .psk = psk,
            .ticket_age_add = ticket_age_add,
            .ticket_lifetime = ticket_lifetime,
            .max_early_data_size = max_early_data_size,
            .cipher_suite = cipher_suite,
            .alpn_protocol = alpn_protocol,
            .server_name = server_name,
        };
    }

    /// Decode a compact ticket into the fixed-capacity struct.
    pub fn decode(bytes: []const u8) DecodeError!SessionTicket {
        const borrowed = try decodeView(bytes);
        return borrowed.toTicket();
    }

    /// True once `age_ms` reaches the ticket's RFC 8446 §4.6.1 lifetime
    /// (clamped to seven days). A zero-lifetime ticket is immediately expired.
    pub fn isExpired(self: *const SessionTicket, age_ms: u32) bool {
        return isLifetimeExpired(self.ticket_lifetime, age_ms);
    }

    /// RFC 8446 §4.6.1 — a ticket must only be offered to the server identity
    /// that issued it. DNS names compare ASCII case-insensitively.
    pub fn matchesServerName(self: *const SessionTicket, server_name: ?[]const u8) bool {
        return serverNameMatches(self.server_name.constSlice(), server_name);
    }

    /// Erase the ticket identity, PSK capacity, and metadata.
    /// The ticket is invalid after this call.
    pub fn secureZero(self: *SessionTicket) void {
        crypto.secureZero(u8, mem.asBytes(self));
    }

    fn assertEncodable(borrowed: *const View) void {
        assert(borrowed.identity.len > 0);
        assert(borrowed.identity.len <= max_identity_len);
        assert(borrowed.psk.len == pskLenFor(borrowed.cipher_suite));
        assert(borrowed.alpn_protocol.len <= max_alpn_len);
        assert(borrowed.server_name.len <= max_server_name_len);
    }

    fn validateView(borrowed: *const View) DecodeError!void {
        if (borrowed.identity.len == 0) return error.EmptyIdentity;
        if (borrowed.identity.len > max_identity_len) return error.IdentityTooLong;
        if (borrowed.psk.len != pskLenFor(borrowed.cipher_suite)) return error.InvalidPskLength;
        if (borrowed.alpn_protocol.len > max_alpn_len) return error.AlpnTooLong;
        if (borrowed.server_name.len > max_server_name_len) return error.ServerNameTooLong;
    }
};

fn pskLenFor(suite: CipherSuite) usize {
    return switch (suite.hash()) {
        .sha256 => 32,
        .sha384 => 48,
    };
}

fn isLifetimeExpired(ticket_lifetime: u32, age_ms: u32) bool {
    if (ticket_lifetime == 0) return true;
    const max_sec: u64 = @min(ticket_lifetime, NewSessionTicket.max_ticket_lifetime_sec);
    return @as(u64, age_ms) >= max_sec * 1000;
}

fn serverNameMatches(stored: []const u8, server_name: ?[]const u8) bool {
    const candidate = server_name orelse "";
    return std.ascii.eqlIgnoreCase(stored, candidate);
}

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
/// Caller-owned storage for a post-handshake handshake message split across
/// records (KeyUpdate or NewSessionTicket, RFC 8446 §5.1). Empty rejects a
/// fragmented message with `error.UnexpectedEof`; bind storage with
/// `bindPostHandshakeStorage` after extraction.
post_handshake_buf: buffer.Slice(u8),
/// Prefix of `post_handshake_buf` already consumed by a returned event; the
/// next receive compacts the pending suffix before appending more bytes.
post_handshake_skip: usize,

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
        .post_handshake_buf = .empty,
        .post_handshake_skip = 0,
    };
}

/// Bind caller-owned storage for reassembling a post-handshake handshake
/// message split across records. The buffer stays borrowed until the session
/// is deinited; `error.HandshakeBufferTooShort` is not required here — a
/// fragment or appended record larger than the buffer surfaces as
/// `error.UnexpectedEof` on the record that overflows, matching the
/// no-allocation handshake path. A completing record is appended whole, so the
/// buffer must hold the pending fragment plus that record when both carry
/// handshake bytes.
pub fn bindPostHandshakeStorage(self: *EstablishedClientSession, storage: []u8) void {
    self.post_handshake_buf = .init(storage);
    self.post_handshake_skip = 0;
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

/// RFC 8446 §7.5 — derive regular exported keying material from the retained
/// exporter secret after compact-session extraction.
pub fn exportKeyingMaterial(
    self: *const EstablishedClientSession,
    label: []const u8,
    context: ?[]const u8,
    out: []u8,
) hkdf.ExportError!void {
    return self.suite.exportKeyingMaterial(label, context, out);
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

/// RFC 8446 §5.5 — true when the next application-data record would reach the
/// suite's AEAD usage limit. Send KeyUpdate(update_not_requested) first; the
/// limit blocks application data only, so KeyUpdate and alerts stay sendable.
pub fn txKeyUpdateDue(self: *const EstablishedClientSession) bool {
    return self.tx.keyUpdateDue();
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
/// (RFC 8446 §4.6.1). `server_name` is the full reference identity
/// authenticated on this connection, address literals included (null for
/// none); `alpn` is the selected protocol (null when none). Both are written
/// into the ticket so a later handshake can bind the offer to the same server
/// identity and ALPN.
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
