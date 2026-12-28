//! Caller-driven TLS 1.3 client transport. No socket or runtime dependency.
//! The caller owns the socket, the readiness loop, and every buffer. The
//! handshake engine and reassembly live in a caller-owned `HandshakeScratch`;
//! `handshake_complete` swaps in the compact `EstablishedClientSession` (#271).

const std = @import("std");
const Certificate = std.crypto.Certificate;
const assert = std.debug.assert;
const EnumSet = std.EnumSet;

const tls = @import("tls");
const alert = tls.alert;
const Handshake = tls.ClientHandshake;
const frame = tls.frame;
const RecordBuffer = tls.RecordBuffer;

const Client = @This();

/// Connection-wide policy. Safe to copy and reuse for every connection.
/// Borrowed storage must outlive every `Client` that copies this.
pub const Options = struct {
    /// A cached session ticket to offer for TLS 1.3 PSK resumption.
    /// `ticket` is borrowed until `handshake_complete`, terminal failure, or
    /// `deinit`: the engine retains slices into it across ServerHello and HRR
    /// retries, so callers must keep its address stable (for example, move it
    /// out of a shared cache into the connection object rather than borrowing
    /// a map entry that can evict mid-handshake).
    pub const Resumption = struct {
        ticket: *const Handshake.SessionTicket,
        /// Elapsed milliseconds since the ticket was received (RFC 8446 §4.2.11.1).
        age_ms: u32,
    };

    /// Trust anchors for the server chain. null rejects the certificate unless
    /// `insecure_no_chain_anchor` is set; this is the same rule the engine
    /// applies, stated once here so a caller cannot omit the decision.
    ca: ?*const Certificate.Bundle = null,
    /// Test/demo opt-out from chain verification. Never set in production.
    insecure_no_chain_anchor: bool = false,
    /// Server certificate identity mode. `.leaf_fingerprint` needs no CA
    /// bundle and leaves fingerprint authorization to the application.
    certificate_identity: tls.certificate.IdentityPolicy = .certificate_authority,
    /// ASCII name for SNI and the identity check: a DNS name matches DNS-ID
    /// SANs, an IPv4 or IPv6 literal matches iPAddress SANs (RFC 9525
    /// §6.2.1) and sends no SNI (RFC 6066 §3). null disables both.
    host_name: ?[]const u8 = null,
    /// Current time in seconds since the Unix epoch, for validity checks.
    now_sec: i64 = 0,
    /// ALPN protocols to offer, in preference order. Empty offers none.
    /// Borrowed for the connection's life: `selectedAlpn()` reports the
    /// chosen entry in this list.
    alpn: []const []const u8 = &.{},
    /// Optional resumption ticket offer. An expired ticket or one whose server
    /// name disagrees with `host_name` falls back silently to a full handshake.
    resumption: ?Resumption = null,
    /// Optional NSS Key Log callback (`SSLKEYLOGFILE` format for Wireshark).
    /// When null, traffic secrets are never retained.
    key_log: ?tls.traffic_secrets.KeyLog = null,
};

/// All working buffers must be disjoint, including handshake reassembly storage.
pub const Buffers = struct {
    /// At least RecordBuffer.min_storage. Holds decrypted plaintext as well.
    record: []u8,
    /// At least frame.max_wire_record_len. Holds at most one outbound record.
    out: []u8,
    /// Optional caller-owned storage for a post-handshake handshake message
    /// split across records (KeyUpdate or NewSessionTicket, RFC 8446 §5.1).
    /// Empty leaves the compact session without reassembly storage and a
    /// fragmented post-handshake message fails with `error.UnexpectedEof`.
    /// The buffer stays borrowed for the connection's life and must be disjoint
    /// from `record` and `out`.
    reassembly: []u8 = &.{},
};

/// One worker's handshake engine and handshake-message reassembly. Pool
/// these by concurrent handshakes, not by live connections: `Client`
/// extracts the compact `EstablishedClientSession` at `handshake_complete`
/// and releases the scratch.
pub const HandshakeScratch = struct {
    hs: Handshake = undefined,
    /// Handshake-message reassembly for the handshake that is running now.
    /// Nothing reads it once the connection is established.
    reassembly: [Handshake.recommended_handshake_storage]u8 = undefined,
    /// Leaf public key retained between Certificate and CertificateVerify.
    leaf_key: [Handshake.leaf_key_storage_len]u8 = undefined,
    /// Retained traffic secrets when `Options.key_log` is non-null; wiped on
    /// `handshake_complete`, failure, or `deinit`.
    traffic_secrets: tls.traffic_secrets.TrafficSecrets = .init(),
    client_random: [32]u8 = @splat(0),
    key_log: ?tls.traffic_secrets.KeyLog = null,
    keylog_emitted: u8 = 0,

    pub const init: HandshakeScratch = .{};
};

pub const InitError = Handshake.ConfigError || error{BufferTooSmall};
pub const Error = tls.errors.HandshakeError || RecordBuffer.NextError ||
    Handshake.StartError || Handshake.SendError || Handshake.AlertError ||
    error{ Closed, HandshakeIncomplete, WouldBlock };

pub const State = enum { handshaking, connected, failed, closed };

pub const Event = union(enum) {
    /// No complete input record remains. Output can still need a socket write.
    need_input,
    /// Drain sendBuffer(), then call next() again without a readiness wait.
    need_output,
    /// One control or fragmented record advanced the protocol. Call next().
    progress,
    /// The server Finished verified. Check selectedAlpn() before use.
    handshake_complete,
    /// Borrowed until consumeApplication() releases every byte.
    application_data: []const u8,
    /// RX already changed keys. The driver queues any required TX response.
    key_update: Handshake.KeyUpdateRequest,
    /// A post-handshake ticket. Borrowed until the next next(); a caller that
    /// wants resumption calls deriveSessionTicket() while it is fresh.
    new_session_ticket: Handshake.NewSessionTicket,
    /// The peer sent close_notify. TX can remain open (RFC 8446 §6.1).
    close_notify,
    /// close_notify already ended RX. TX can remain open.
    closed,
};

const Flag = enum { input_ended, rx_closed, tx_closed, resumed };

/// Non-null while the handshaking arm owns `scratch.hs`; null once the
/// compact session has replaced it.
scratch: ?*HandshakeScratch,
session: tls.EstablishedClientSession,
/// Selected ALPN protocol, borrowed from the caller's offered list.
alpn: ?[]const u8,
/// SHA-256 of the authenticated server leaf, captured before extraction.
peer_fingerprint: ?tls.certificate.Fingerprint,
/// Full reference identity from `Options.host_name` (literals included),
/// captured for ticket binding after extraction. Borrowed from the caller.
server_name: ?[]const u8,
records: RecordBuffer,
out: []u8,
/// Borrowed from `Buffers.reassembly`; rebound onto the extracted session.
reassembly: []u8 = &.{},
pending_send: []const u8,
pending_application: []const u8,
resumption: ?Options.Resumption,
state: State,
flags: EnumSet(Flag),
failure: ?Error,
fatal_alert: ?alert.Description,
/// ClientHello has been produced and handed to the driver.
started: bool,

/// Initialize in its final slot with one connection's fresh keys and storage.
/// This performs no handshake or transport I/O: the ClientHello is produced by
/// the first `next()`. A failed init acquires no resources. `Config.reassembly`
/// must be null; `scratch` supplies it and outlives the handshake.
pub fn init(
    self: *Client,
    options: *const Options,
    scratch: *HandshakeScratch,
    config: Handshake.Config,
    buffers: Buffers,
) InitError!void {
    if (buffers.record.len < RecordBuffer.min_storage) return error.BufferTooSmall;
    if (buffers.out.len < frame.max_wire_record_len) return error.BufferTooSmall;
    assert(config.reassembly == null);
    assert(config.leaf_key_storage == null);
    var resolved = config;
    resolved.bundle = options.ca;
    resolved.insecure_no_chain_anchor = options.insecure_no_chain_anchor;
    resolved.certificate_identity = options.certificate_identity;
    resolved.host_name = options.host_name;
    resolved.now_sec = options.now_sec;
    resolved.alpn_protocols = options.alpn;
    resolved.reassembly = &scratch.reassembly;
    resolved.leaf_key_storage = &scratch.leaf_key;
    if (options.key_log) |cb| {
        assert(config.traffic_secrets == null);
        scratch.traffic_secrets = .init();
        scratch.client_random = resolved.random.data;
        scratch.key_log = cb;
        scratch.keylog_emitted = 0;
        resolved.traffic_secrets = &scratch.traffic_secrets;
    } else {
        scratch.key_log = null;
        scratch.keylog_emitted = 0;
    }
    try resolved.validate();
    scratch.hs = .init(resolved);
    self.* = .{
        .scratch = scratch,
        .session = undefined,
        .alpn = null,
        .peer_fingerprint = null,
        .server_name = options.host_name,
        .records = .init(buffers.record),
        .out = buffers.out,
        .reassembly = buffers.reassembly,
        .pending_send = &.{},
        .pending_application = &.{},
        .resumption = options.resumption,
        .state = .handshaking,
        .flags = .empty,
        .failure = null,
        .fatal_alert = null,
        .started = false,
    };
}

/// Release backend state and inline secrets. Does not erase borrowed buffers.
/// Repeated deinit calls are harmless.
// ziglint-ignore: Z030 -- closed is an initialized tombstone for idempotent teardown.
pub fn deinit(self: *Client) void {
    if (self.state == .closed) return;
    if (self.scratch) |scratch| {
        if (scratch.key_log != null) {
            self.flushKeyLog();
            scratch.traffic_secrets.secureZero();
            scratch.key_log = null;
            scratch.keylog_emitted = 0;
        }
        scratch.hs.deinit();
        self.scratch = null;
    } else {
        self.session.deinit();
    }
    self.pending_send = &.{};
    self.pending_application = &.{};
    self.resumption = null;
    self.fatal_alert = null;
    self.state = .closed;
}

fn engineCompleteWrite(self: *Client) void {
    if (self.scratch) |scratch| return scratch.hs.completeWrite();
    self.session.completeWrite();
}

fn hasPendingKeyUpdateResponse(self: *const Client) bool {
    if (self.scratch) |scratch| return scratch.hs.hasPendingKeyUpdateResponse();
    return self.session.hasPendingKeyUpdateResponse();
}

/// RFC 8446 §5.5 — true when the TX key is one record away from its AEAD
/// usage limit, so a KeyUpdate(update_not_requested) precedes the next
/// application-data record.
fn engineKeyUpdateDue(self: *const Client) bool {
    if (self.scratch) |scratch| {
        return scratch.hs.isConnected() and scratch.hs.txKeyUpdateDue();
    }
    return self.session.txKeyUpdateDue();
}

fn engineHandleRecord(
    self: *Client,
    record: []u8,
    out: []u8,
) Handshake.HandleError!Handshake.Event {
    if (self.scratch) |scratch| return scratch.hs.handleRecord(record, out);
    return self.session.handle(record, out);
}

fn engineReceiveRecord(
    self: *Client,
    record: []u8,
) Handshake.ReceiveError!Handshake.ReceiveEvent {
    if (self.scratch) |scratch| return scratch.hs.receiveRecord(record);
    return self.session.receive(record);
}

fn engineSendKeyUpdate(
    self: *Client,
    out: []u8,
    request: Handshake.KeyUpdateRequest,
) Handshake.SendError![]const u8 {
    if (self.scratch) |scratch| return scratch.hs.sendKeyUpdate(out, request);
    return self.session.sendKeyUpdate(out, request);
}

fn engineSendApplicationData(
    self: *Client,
    plaintext: []const u8,
    out: []u8,
) Handshake.SendError![]const u8 {
    if (self.scratch) |scratch| return scratch.hs.sendApplicationData(plaintext, out);
    return self.session.sendApplicationData(plaintext, out);
}

fn engineSendAlert(
    self: *Client,
    description: alert.Description,
    out: []u8,
) Handshake.AlertError![]const u8 {
    if (self.scratch) |scratch| return scratch.hs.sendAlert(description, out);
    return self.session.sendAlert(description, out);
}

fn engineLastPeerAlert(self: *const Client) ?alert.Alert {
    if (self.scratch) |scratch| return scratch.hs.lastPeerAlert();
    return self.session.lastPeerAlert();
}

/// Destination for a nonblocking socket read. An empty slice is backpressure,
/// not transport EOF.
pub fn receiveBuffer(self: *Client) []u8 {
    if (self.state == .failed or self.state == .closed) return &.{};
    if (self.flags.contains(.input_ended) or self.flags.contains(.rx_closed)) return &.{};
    if (self.pending_application.len != 0) return &.{};
    return self.records.writable();
}

/// Commit bytes written into the last receiveBuffer(). Zero commits no bytes.
pub fn received(self: *Client, n: usize) void {
    assert(self.state == .handshaking or self.state == .connected);
    assert(!self.flags.contains(.input_ended));
    assert(!self.flags.contains(.rx_closed));
    assert(self.pending_application.len == 0);
    self.records.advance(n);
}

/// Report transport EOF. next() drains buffered records and plaintext first.
pub fn endInput(self: *Client) void {
    self.flags.insert(.input_ended);
}

/// Wire bytes ready for a nonblocking socket write. EAGAIN consumes nothing.
pub fn sendBuffer(self: *const Client) []const u8 {
    return self.pending_send;
}

/// Acknowledge only bytes the transport accepted. Partial writes retain the tail.
pub fn sent(self: *Client, n: usize) void {
    assert(n <= self.pending_send.len);
    if (n == 0) return;
    self.pending_send = self.pending_send[n..];
    if (self.pending_send.len == 0) self.engineCompleteWrite();
}

/// Release plaintext from the most recent application_data event.
pub fn consumeApplication(self: *Client, n: usize) void {
    assert(n <= self.pending_application.len);
    self.pending_application = self.pending_application[n..];
}

pub fn isConnected(self: *const Client) bool {
    return self.state == .connected;
}

/// True after `handshake_complete` when the server selected our offered
/// resumption ticket (false for full handshakes or before completion).
pub fn isResumed(self: *const Client) bool {
    return self.isConnected() and self.flags.contains(.resumed);
}

/// Null before the authenticated handshake_complete event, or without ALPN.
/// Requiring a protocol is caller policy: this reports, it does not enforce.
pub fn selectedAlpn(self: *const Client) ?[]const u8 {
    return if (self.isConnected()) self.alpn else null;
}

/// SHA-256 of the authenticated server leaf DER. Null before connection and
/// after PSK authentication. The application authorizes this identity.
pub fn peerCertificateFingerprint(self: *const Client) ?tls.certificate.Fingerprint {
    return if (self.isConnected()) self.peer_fingerprint else null;
}

/// Exact peer alert behind PeerAlert. Read it the moment next() returns that
/// error; it is null once the transport reaches .closed.
pub fn lastPeerAlert(self: *const Client) ?alert.Alert {
    return if (self.state == .closed) null else self.engineLastPeerAlert();
}

/// Derive a storable ticket from a new_session_ticket event while it is fresh.
/// `error.TicketIdentityTooLong` is non-fatal for the connection: ignore the
/// oversized foreign ticket and keep using the session.
pub fn deriveSessionTicket(
    self: *const Client,
    nst: Handshake.NewSessionTicket,
) error{ NoResumptionSecret, TicketIdentityTooLong }!Handshake.SessionTicket {
    assert(self.state == .connected);
    if (self.scratch) |scratch| return scratch.hs.deriveSessionTicket(nst);
    return self.session.deriveSessionTicket(nst, self.server_name, self.alpn);
}

/// Advance the protocol. No internal loop can monopolize a slot.
pub fn next(self: *Client) Error!Event {
    if (self.state == .closed) return error.Closed;
    if (self.failure) |err| {
        self.prepareFatalAlert();
        return err;
    }
    if (self.pending_send.len != 0) return .need_output;

    if (!self.started) {
        self.pending_send = self.startClientHello() catch |err| return self.fail(err);
        self.started = true;
        return .need_output;
    }

    // The client Finished authenticated the server and is on the wire.
    if (self.state == .handshaking and self.scratch.?.hs.isConnected()) {
        self.establish();
        return .handshake_complete;
    }
    if (self.state == .connected and !self.flags.contains(.tx_closed) and
        (self.hasPendingKeyUpdateResponse() or self.engineKeyUpdateDue()))
    {
        self.pending_send = self.engineSendKeyUpdate(self.out, .update_not_requested) catch |err|
            return self.fail(err);
        return .need_output;
    }
    if (self.pending_application.len != 0) return .{ .application_data = self.pending_application };
    if (self.flags.contains(.rx_closed)) return .closed;

    const record = (self.records.next() catch |err| return self.fail(err)) orelse {
        if (self.flags.contains(.input_ended)) {
            // EOF is a transport truncation, not a peer protocol error to answer.
            self.failure = error.UnexpectedEof;
            self.state = .failed;
            return error.UnexpectedEof;
        }
        return .need_input;
    };
    return if (self.state == .handshaking)
        self.handshakeRecord(record)
    else
        self.connectedRecord(record);
}

/// Encrypt one fragment, up to max_plaintext_len. Returns the accepted byte count.
/// When TX is at the AEAD usage-limit threshold, queues
/// KeyUpdate(update_not_requested) and returns `error.WouldBlock` without
/// accepting plaintext; drain sendBuffer() and retry (RFC 8446 §5.5).
pub fn write(self: *Client, plaintext: []const u8) Error!usize {
    try self.checkWrite();
    if (plaintext.len == 0) return 0;
    if (self.engineKeyUpdateDue()) {
        self.pending_send = self.engineSendKeyUpdate(self.out, .update_not_requested) catch |err|
            return self.fail(err);
        return error.WouldBlock;
    }
    const n = @min(plaintext.len, frame.max_plaintext_len);
    self.pending_send = self.engineSendApplicationData(plaintext[0..n], self.out) catch |err|
        return self.fail(err);
    return n;
}

/// Queue close_notify after all accepted application bytes. Does not close a
/// file descriptor. RX stays open (RFC 8446 §6.1).
pub fn closeWrite(self: *Client) Error!void {
    if (self.flags.contains(.tx_closed)) return;
    try self.checkWrite();
    self.pending_send = self.engineSendAlert(.close_notify, self.out) catch |err|
        return self.fail(err);
    self.flags.insert(.tx_closed);
}

fn startClientHello(self: *Client) Handshake.StartError![]const u8 {
    const offer = self.resumption;
    self.resumption = null;
    if (offer) |resumption| {
        if (!resumption.ticket.isExpired(resumption.age_ms) and
            resumption.ticket.matchesServerName(self.server_name))
        {
            return self.scratch.?.hs.startWithPsk(self.out, .{ .resumption = .{
                .ticket = resumption.ticket,
                .age_ms = resumption.age_ms,
            } });
        }
    }
    return self.scratch.?.hs.start(self.out);
}

fn checkWrite(self: *const Client) Error!void {
    if (self.failure) |err| return err;
    switch (self.state) {
        .closed, .failed => return error.Closed,
        .handshaking => return error.HandshakeIncomplete,
        .connected => {},
    }
    if (self.flags.contains(.tx_closed)) return error.Closed;
    if (self.pending_send.len != 0) return error.WouldBlock;
    if (self.hasPendingKeyUpdateResponse()) return error.WouldBlock;
}

fn handshakeRecord(self: *Client, record: []u8) Error!Event {
    const event = self.engineHandleRecord(record, self.out) catch |err| {
        self.flushKeyLog();
        return self.fail(err);
    };
    self.flushKeyLog();
    return switch (event) {
        .write => |bytes| blk: {
            self.pending_send = bytes;
            break :blk .need_output;
        },
        .none => .progress,
        // A server never sends application data before its Finished; the
        // engine routes this arm anyway, so surface the bytes rather than drop them.
        .application_data => |bytes| self.application(bytes),
        // close_notify cannot authenticate an incomplete handshake.
        .closed => self.fail(error.UnexpectedEof),
        .key_update, .new_session_ticket => self.fail(error.UnexpectedRecord),
    };
}

fn connectedRecord(self: *Client, record: []u8) Error!Event {
    const event = self.engineReceiveRecord(record) catch |err| return self.fail(err);
    return switch (event) {
        .none => .progress,
        .application_data => |bytes| self.application(bytes),
        .key_update => |request| .{ .key_update = request },
        .new_session_ticket => |ticket| .{ .new_session_ticket = ticket },
        .closed => blk: {
            self.flags.insert(.rx_closed);
            break :blk .close_notify;
        },
    };
}

/// Swap the handshake engine for the compact established session. The
/// caller's scratch is released (the husk is deinitialized and wiped out of
/// the engine), so it can serve another handshake immediately.
fn establish(self: *Client) void {
    self.flushKeyLog();
    const scratch = self.scratch.?;
    const hs = &scratch.hs;
    assert(hs.isConnected());
    const alpn = hs.selectedAlpnProtocol();
    const resumed = hs.isResumed();
    const fingerprint = hs.peerCertificateFingerprint();
    self.session = hs.extractEstablished();
    // The handshake scratch is released here; never leave the session holding
    // its buffer. Bind the caller's persistent reassembly slice instead.
    self.session.bindPostHandshakeStorage(self.reassembly);
    if (scratch.key_log != null) {
        scratch.traffic_secrets.secureZero();
        scratch.key_log = null;
        scratch.keylog_emitted = 0;
    }
    hs.deinit();
    self.scratch = null;
    self.alpn = alpn;
    self.peer_fingerprint = fingerprint;
    if (resumed) self.flags.insert(.resumed);
    self.state = .connected;
}

fn flushKeyLog(self: *Client) void {
    const scratch = self.scratch orelse return;
    const cb = scratch.key_log orelse return;
    const secrets = &scratch.traffic_secrets;
    const cr = &scratch.client_random;

    const Label = tls.traffic_secrets.KeyLogLabel;
    var entries = .{
        .{ 0, Label.client_early_traffic_secret, &secrets.client_early },
        .{ 1, Label.client_handshake_traffic_secret, &secrets.client_handshake },
        .{ 2, Label.server_handshake_traffic_secret, &secrets.server_handshake },
        .{ 3, Label.client_traffic_secret_0, &secrets.client_application },
        .{ 4, Label.server_traffic_secret_0, &secrets.server_application },
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&entries));
    inline for (&entries) |*entry| {
        const bit: u8 = @as(u8, 1) << entry[0];
        if ((scratch.keylog_emitted & bit) == 0) {
            if (entry[2].*) |*secret| {
                cb.logLine(entry[1], cr, secret.bytes());
                scratch.keylog_emitted |= bit;
            }
        }
    }
}

fn application(self: *Client, bytes: []const u8) Event {
    if (bytes.len == 0) return .progress;
    self.pending_application = bytes;
    return .{ .application_data = self.pending_application };
}

fn fail(self: *Client, err: Error) Error {
    // The HandshakeScratch contract says retained traffic secrets are wiped on
    // failure. Flush what was derived first (so the key log still describes
    // the failed handshake), then wipe the retained copies.
    if (self.scratch) |scratch| {
        if (scratch.key_log != null) {
            self.flushKeyLog();
            scratch.traffic_secrets.secureZero();
            scratch.key_log = null;
            scratch.keylog_emitted = 0;
        }
    }
    self.failure = err;
    self.state = .failed;
    if (err == error.PeerAlert) {
        // RFC 8446 §6.2: abort without any further output, even a pending tail.
        self.pending_send = &.{};
    } else {
        self.fatal_alert = alert.alertForError(err);
        self.prepareFatalAlert();
    }
    return err;
}

fn prepareFatalAlert(self: *Client) void {
    if (self.pending_send.len != 0 or self.flags.contains(.tx_closed)) return;
    const description = self.fatal_alert orelse return;
    self.fatal_alert = null;
    // The original error remains available if the backend cannot encode an alert.
    self.pending_send = self.engineSendAlert(description, self.out) catch return;
}
